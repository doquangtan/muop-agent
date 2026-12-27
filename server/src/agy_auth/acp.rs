//! Client tối thiểu cho `agy acp` (Agent Client Protocol, JSON-RPC qua stdio). Đây là giao diện native của agy
//! để hỏi trạng thái tài khoản, thay cho việc đọc log hay gọi hub:
//! - đăng nhập: `session/list` trả `-32000 Authentication required` khi chưa đăng nhập, và danh sách khi đã đăng nhập
//!   (chỉ đọc, không tạo phiên, không mở luồng OAuth);
//! - gói: `authenticate` trả `_meta.antigravity.tier.name` (ví dụ "Google AI Pro"). Chỉ gọi khi đã đăng nhập, vì khi
//!   chưa đăng nhập `authenticate` có thể mở luồng OAuth.
//! Mỗi lần hỏi chạy một tiến trình `agy acp` rồi tắt nó đi.

use super::AccountKey;
use crate::chat::AGY_APP_DATA_ARG;
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::io::{BufRead, BufReader, Write};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::sync::Mutex;
use std::thread;
use std::time::{Duration, Instant};

/// Thời gian chờ mỗi request
const REQUEST_TIMEOUT: Duration = Duration::from_secs(20);
/// Thời gian giữ kết quả hỏi tài khoản (mỗi lần hỏi chạy một tiến trình `agy acp`, ~2 giây)
const ACCOUNT_CACHE_TTL: Duration = Duration::from_secs(20);
/// Kết quả gần nhất của `account_state` theo tài khoản và thời điểm lấy
static ACCOUNT_CACHE: Mutex<BTreeMap<AccountKey, (Instant, AccountState)>> =
    Mutex::new(BTreeMap::new());
/// Mã JSON-RPC của "Authentication required" (chưa đăng nhập)
const AUTH_REQUIRED: i64 = -32000;

/// Trạng thái tài khoản đọc từ ACP
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AccountState {
    pub logged_in: bool,
    /// Tên gói (ví dụ "Google AI Pro"); rỗng nếu chưa đăng nhập hoặc agy không trả gói
    pub tier: String,
}

#[derive(Debug)]
enum AcpError {
    /// Server trả `error` JSON-RPC
    Rpc { code: i64, message: String },
    /// Lỗi tiến trình, ghi stdin, hết giờ, hoặc phản hồi không hợp lệ
    Transport(String),
}

impl std::fmt::Display for AcpError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            AcpError::Rpc { code, message } => write!(f, "{code} {message}"),
            AcpError::Transport(e) => write!(f, "{e}"),
        }
    }
}

struct AcpProcess {
    child: Child,
    stdin: ChildStdin,
    lines: Receiver<Value>,
    next_id: u64,
    /// Tiến trình nằm trong nhóm riêng (sandbox: bwrap → bwrap → agy), dừng cả nhóm khi bỏ
    own_group: bool,
}

impl AcpProcess {
    /// Tài khoản chính chạy `agy acp` trực tiếp; sandbox chạy qua `agy_sandbox::wrap_command` (HOME riêng)
    fn start(key: &AccountKey) -> Result<Self, String> {
        let acp_args = ["acp", AGY_APP_DATA_ARG];
        let (mut cmd, own_group) = match key {
            AccountKey::Main => {
                let agy = crate::chat::agy_bin()?;
                let mut cmd = Command::new(agy);
                cmd.args(acp_args);
                (cmd, false)
            }
            AccountKey::Sandbox(id) => (super::sandbox_agy_command(id, &acp_args, &[])?, true),
        };
        #[cfg(unix)]
        if own_group {
            use std::os::unix::process::CommandExt;
            cmd.process_group(0);
        }
        let mut child = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| format!("Không chạy được agy acp: {e}"))?;
        let stdin = child.stdin.take().ok_or("agy acp không có stdin")?;
        let stdout = child.stdout.take().ok_or("agy acp không có stdout")?;
        // Luồng đọc riêng để việc chờ có thể hết giờ (đọc stdout trực tiếp sẽ treo)
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                if let Ok(value) = serde_json::from_str::<Value>(&line) {
                    if tx.send(value).is_err() {
                        break;
                    }
                }
            }
        });
        Ok(Self {
            child,
            stdin,
            lines: rx,
            next_id: 1,
            own_group,
        })
    }

    /// Gửi một request và đợi phản hồi có cùng id. Bỏ qua notification (`session/update`...).
    fn request(&mut self, method: &str, params: Value) -> Result<Value, AcpError> {
        let id = self.next_id;
        self.next_id += 1;
        let msg = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
        writeln!(self.stdin, "{msg}")
            .and_then(|_| self.stdin.flush())
            .map_err(|e| AcpError::Transport(format!("Không gửi được {method}: {e}")))?;
        let deadline = Instant::now() + REQUEST_TIMEOUT;
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            match self.lines.recv_timeout(left) {
                Ok(value) => {
                    if value.get("id").and_then(Value::as_u64) != Some(id) {
                        continue;
                    }
                    if let Some(err) = value.get("error") {
                        return Err(AcpError::Rpc {
                            code: err.get("code").and_then(Value::as_i64).unwrap_or(0),
                            message: err
                                .get("message")
                                .and_then(Value::as_str)
                                .unwrap_or("")
                                .to_string(),
                        });
                    }
                    return Ok(value.get("result").cloned().unwrap_or(Value::Null));
                }
                Err(RecvTimeoutError::Timeout) => {
                    return Err(AcpError::Transport(format!("{method} hết giờ")));
                }
                Err(RecvTimeoutError::Disconnected) => {
                    return Err(AcpError::Transport(format!(
                        "agy acp đã thoát trước khi trả lời {method}"
                    )));
                }
            }
        }
    }
}

impl Drop for AcpProcess {
    fn drop(&mut self) {
        #[cfg(unix)]
        if self.own_group {
            // Nhóm tiến trình do `process_group(0)`: pgid = pid của bwrap ngoài cùng
            // SAFETY: killpg chỉ gửi tín hiệu tới nhóm của tiến trình con vừa tạo.
            unsafe {
                libc::killpg(self.child.id() as libc::pid_t, libc::SIGKILL);
            }
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// Đăng nhập và gói của tài khoản agy đang dùng (hỏi qua ACP, không đọc log).
/// Lỗi tiến trình hoặc hết giờ trả `Err`, để người gọi không nhầm là chưa đăng nhập.
pub fn account_state() -> Result<AccountState, String> {
    account_state_for(&AccountKey::Main)
}

/// Như [`account_state`] cho tài khoản `key`. Tài khoản sandbox chỉ hỏi ACP trong sandbox của nó
/// (không dùng hub: hub đang chạy là của tài khoản chính, và quy tắc 8.6l không dùng hub để kiểm tra đăng nhập).
pub fn account_state_for(key: &AccountKey) -> Result<AccountState, String> {
    if let Ok(guard) = ACCOUNT_CACHE.lock() {
        if let Some((at, state)) = guard.get(key) {
            if at.elapsed() < ACCOUNT_CACHE_TTL {
                return Ok(state.clone());
            }
        }
    }
    let state = match key {
        // Hỏi hub trước, như extension Antigravity (`GetUserStatus`). ACP chỉ dùng khi hub không trả lời được.
        AccountKey::Main => match account_state_via_hub() {
            Ok(state) => state,
            Err(_) => query_account_state(key)?,
        },
        AccountKey::Sandbox(_) => query_account_state(key)?,
    };
    if let Ok(mut guard) = ACCOUNT_CACHE.lock() {
        guard.insert(key.clone(), (Instant::now(), state.clone()));
    }
    Ok(state)
}

/// Trạng thái tài khoản qua hub: `GetUserStatus` (cùng RPC extension dùng). Lỗi hub trả `Err` để dùng ACP dự phòng.
pub fn account_state_via_hub() -> Result<AccountState, String> {
    let client = crate::agy_account::login_hub_client()?;
    let v = client.call(
        "GetUserStatus",
        &json!({}),
        std::time::Duration::from_secs(10),
    )?;
    parse_hub_account_state(&v)
}

/// Đọc `GetUserStatus` của hub (hàm thuần, có test). Có email: đã đăng nhập, gói lấy từ `planName`.
/// Thông báo "not logged into" trong `cascadeModelConfigData`: chưa đăng nhập. Khác: `Err`.
pub(crate) fn parse_hub_account_state(v: &Value) -> Result<AccountState, String> {
    let email = v
        .pointer("/userStatus/email")
        .and_then(Value::as_str)
        .filter(|e| !e.is_empty());
    if email.is_some() {
        let tier = v
            .pointer("/userStatus/planStatus/planInfo/planName")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        return Ok(AccountState {
            logged_in: true,
            tier,
        });
    }
    let err = v
        .pointer("/userStatus/cascadeModelConfigData/errorMessage")
        .and_then(Value::as_str)
        .unwrap_or("");
    if err.contains("not logged into") {
        return Ok(AccountState {
            logged_in: false,
            tier: String::new(),
        });
    }
    Err(format!("hub chưa trả trạng thái tài khoản: {err}"))
}

/// Bỏ cache trạng thái của một tài khoản; tài khoản khác giữ nguyên
pub fn invalidate_account_cache_for(key: &AccountKey) {
    if let Ok(mut guard) = ACCOUNT_CACHE.lock() {
        guard.remove(key);
    }
}

fn query_account_state(key: &AccountKey) -> Result<AccountState, String> {
    let mut acp = AcpProcess::start(key)?;
    acp.request(
        "initialize",
        json!({"protocolVersion": 1, "clientCapabilities": {}}),
    )
    .map_err(|e| e.to_string())?;
    match acp.request("session/list", json!({})) {
        Ok(_) => {}
        Err(AcpError::Rpc { code, .. }) if code == AUTH_REQUIRED => {
            return Ok(AccountState {
                logged_in: false,
                tier: String::new(),
            });
        }
        Err(e) => return Err(e.to_string()),
    }
    // Đã đăng nhập: `authenticate` chỉ trả gói (không đổi trạng thái đăng nhập)
    let tier = acp
        .request("authenticate", json!({"methodId": "oauth-personal"}))
        .ok()
        .as_ref()
        .and_then(tier_name)
        .unwrap_or_default();
    Ok(AccountState {
        logged_in: true,
        tier,
    })
}

/// Tên gói trong phản hồi `authenticate` hoặc `session/new`: `_meta.antigravity.tier.name`
pub(crate) fn tier_name(result: &Value) -> Option<String> {
    result
        .pointer("/_meta/antigravity/tier/name")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

/// Danh sách model của tài khoản (id, tên hiển thị) từ `session/new`. Phiên tạm được đóng ngay và không gửi
/// prompt nên không tốn quota. Chưa đăng nhập thì ACP trả lỗi và hàm này trả `Err` (người gọi giữ danh sách cũ).
pub fn list_models() -> Result<Vec<(String, String)>, String> {
    // Hỏi hub trước (`GetAvailableModels`, cùng RPC extension dùng). ACP chỉ dùng khi hub không trả được.
    match list_models_via_hub() {
        Ok(models) => Ok(models),
        Err(_) => list_models_via_acp(),
    }
}

/// Danh sách model qua hub (`GetAvailableModels`), đã lọc bằng [`hub_chat_models`].
pub fn list_models_via_hub() -> Result<Vec<(String, String)>, String> {
    let client = crate::agy_account::login_hub_client()?;
    models_from_hub(&client)
}

/// Danh sách model qua hub của đúng tài khoản `key` (mở hub nếu chưa chạy). Dùng cho tài khoản sandbox.
pub fn list_models_via_hub_for(key: &AccountKey) -> Result<Vec<(String, String)>, String> {
    let client = crate::agy_account::ensure_hub_for(key)?;
    models_from_hub(&client)
}

fn models_from_hub(client: &crate::agy_hub::HubClient) -> Result<Vec<(String, String)>, String> {
    let v = client.call(
        "GetAvailableModels",
        &json!({}),
        std::time::Duration::from_secs(20),
    )?;
    let models = hub_chat_models(&v);
    if models.is_empty() {
        return Err("hub không trả danh sách model".into());
    }
    Ok(models)
}

/// Danh sách model chat/agent của `GetAvailableModels`, sắp theo phiên bản mới nhất trước.
/// - Khi hub trả `response.agentModelSorts` (cùng allowlist với `agy models` và
///   `GetUserStatus.cascadeModelConfigData.clientModelConfigs`), chỉ giữ các model nằm trong
///   allowlist đó và không nằm trong `deprecatedModelIds`.
/// - Dự phòng khi thiếu `agentModelSorts`: loại `deprecatedModelIds`, các nhóm non-chat
///   (`commandModelIds`, `imageGenerationModelIds`, `mqueryModelIds`, `webSearchModelIds`,
///   `commitMessageModelIds`, `audioTranscriptionModelIds`, `tieredModelIds`) và id nội bộ
///   (`tab_*`, `*-sonar`, `*-worker*`, `*-tiered*`).
/// Hàm thuần, có test.
pub(crate) fn hub_chat_models(v: &Value) -> Vec<(String, String)> {
    let Some(models) = v.pointer("/response/models").and_then(Value::as_object) else {
        return Vec::new();
    };
    let deprecated: std::collections::HashSet<&str> = v
        .pointer("/response/deprecatedModelIds")
        .and_then(Value::as_object)
        .map(|obj| obj.keys().map(String::as_str).collect())
        .unwrap_or_default();
    let allowed = collect_agent_sort_ids(v);
    let excluded = if allowed.is_empty() {
        collect_non_chat_model_ids(v)
    } else {
        std::collections::HashSet::new()
    };

    let mut out: Vec<(String, String)> = models
        .iter()
        .filter(|(id, _)| {
            let key = id.as_str();
            if deprecated.contains(key) || is_disabled_model_id(key) {
                return false;
            }
            if !allowed.is_empty() {
                return allowed.contains(key);
            }
            !excluded.contains(key) && !is_internal_hub_model_id(key)
        })
        .map(|(id, info)| {
            let name = info
                .get("displayName")
                .and_then(Value::as_str)
                .filter(|n| !n.trim().is_empty())
                .unwrap_or(id)
                .trim()
                .to_string();
            (id.clone(), name)
        })
        .collect();
    sort_agy_models(&mut out);
    out
}

fn collect_agent_sort_ids(v: &Value) -> std::collections::HashSet<&str> {
    let mut out = std::collections::HashSet::new();
    let Some(sorts) = v
        .pointer("/response/agentModelSorts")
        .and_then(Value::as_array)
    else {
        return out;
    };
    for sort in sorts {
        let Some(groups) = sort.get("groups").and_then(Value::as_array) else {
            continue;
        };
        for group in groups {
            let Some(ids) = group.get("modelIds").and_then(Value::as_array) else {
                continue;
            };
            for id in ids.iter().filter_map(Value::as_str) {
                if !id.is_empty() {
                    out.insert(id);
                }
            }
        }
    }
    out
}

fn collect_non_chat_model_ids(v: &Value) -> std::collections::HashSet<&str> {
    let mut out = std::collections::HashSet::new();
    for path in [
        "/response/commandModelIds",
        "/response/imageGenerationModelIds",
        "/response/mqueryModelIds",
        "/response/webSearchModelIds",
        "/response/commitMessageModelIds",
        "/response/audioTranscriptionModelIds",
    ] {
        if let Some(arr) = v.pointer(path).and_then(Value::as_array) {
            for id in arr.iter().filter_map(Value::as_str) {
                out.insert(id);
            }
        }
    }
    if let Some(tiered) = v
        .pointer("/response/tieredModelIds")
        .and_then(Value::as_object)
    {
        for arr in tiered.values().filter_map(Value::as_array) {
            for id in arr.iter().filter_map(Value::as_str) {
                out.insert(id);
            }
        }
    }
    out
}

fn is_internal_hub_model_id(id: &str) -> bool {
    let lower = id.to_ascii_lowercase();
    lower.starts_with("tab_")
        || lower.contains("-sonar")
        || lower.contains("-worker")
        || lower.contains("-tiered")
}

/// Model agy bị tài khoản vô hiệu hóa có hậu tố `-disabled` (ví dụ `gemini-4-neon-disabled`). Không đưa vào
/// danh sách chọn model (chat và điều phối), kể cả khi tên hiển thị không đổi.
pub(crate) fn is_disabled_model_id(id: &str) -> bool {
    id.trim().ends_with("-disabled")
}

/// Ưu tiên model Gemini lên đầu trong danh sách model agy, sau đó đến các model khác (Claude, GPT, Orchestrator, Tab...).
/// Trong cùng nhóm ưu tiên, sắp theo số phiên bản mới nhất trước rồi theo id tăng dần.
pub(crate) fn sort_agy_models(models: &mut [(String, String)]) {
    models.sort_by(|a, b| {
        agy_model_priority(&a.0, &a.1)
            .cmp(&agy_model_priority(&b.0, &b.1))
            .then_with(|| model_version_key(&b.0).cmp(&model_version_key(&a.0)))
            .then_with(|| a.0.cmp(&b.0))
    });
}

fn agy_model_priority(id: &str, display_name: &str) -> u8 {
    let lower_id = id.to_ascii_lowercase();
    let lower_name = display_name.trim().to_ascii_lowercase();
    let is_orchestrator = lower_id.contains("orchestrator") || lower_name.contains("orchestrator");
    let is_gemini = !is_orchestrator
        && (lower_id.starts_with("gemini-")
            || lower_id.starts_with("gemini_")
            || lower_name.starts_with("gemini"));
    if is_gemini {
        0
    } else {
        1
    }
}

/// Số phiên bản của model id để sắp xếp: `claude-opus-5-5-high` → [5,5], `gemini-3.1-flash` → [3,1],
/// `gemini-4-hydrogen` → [4]. Id không có số (ví dụ `tab_flash_lite_preview`) → [] (xếp cuối khi giảm dần).
pub(crate) fn model_version_key(id: &str) -> Vec<u64> {
    let mut out = Vec::new();
    for part in id.split('-') {
        let is_version = !part.is_empty()
            && part
                .split('.')
                .all(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()));
        if is_version {
            out.extend(part.split('.').filter_map(|n| n.parse::<u64>().ok()));
        }
    }
    out
}

fn list_models_via_acp() -> Result<Vec<(String, String)>, String> {
    list_models_via_acp_for(&AccountKey::Main)
}

/// Danh sách model qua `session/new` của `agy acp` chạy đúng tài khoản `key` (sandbox: trong bwrap của nó).
/// Dùng cho tài khoản sandbox khi hub của tài khoản đó không có token (xem `docs/handoff/8.31`).
pub fn list_models_via_acp_for(key: &AccountKey) -> Result<Vec<(String, String)>, String> {
    let mut acp = AcpProcess::start(key)?;
    acp.request(
        "initialize",
        json!({"protocolVersion": 1, "clientCapabilities": {}}),
    )
    .map_err(|e| e.to_string())?;
    let cwd = crate::infra::paths::home_dir()
        .to_string_lossy()
        .into_owned();
    let result = acp
        .request("session/new", json!({"cwd": cwd, "mcpServers": []}))
        .map_err(|e| e.to_string())?;
    if let Some(session_id) = result.get("sessionId").and_then(Value::as_str) {
        let _ = acp.request("session/close", json!({"sessionId": session_id}));
    }
    let mut models: Vec<(String, String)> = result
        .pointer("/models/availableModels")
        .and_then(Value::as_array)
        .map(|items| {
            items
                .iter()
                .filter_map(|m| {
                    let id = m.get("modelId")?.as_str()?.trim();
                    if is_disabled_model_id(id) {
                        return None;
                    }
                    let name = m.get("name")?.as_str()?.trim();
                    (!id.is_empty()).then(|| (id.to_string(), name.to_string()))
                })
                .collect()
        })
        .unwrap_or_default();
    if models.is_empty() {
        return Err("agy acp không trả danh sách model".into());
    }
    sort_agy_models(&mut models);
    Ok(models)
}

/// Hỏi agy qua ACP để CLI dùng token hiện tại (làm mới khi sắp hết hạn). Không dùng cache. Kết quả không quan trọng:
/// việc token có được làm mới hay không được kiểm tra bằng hạn trong file token.
pub fn touch_auth() -> Result<(), String> {
    let mut acp = AcpProcess::start(&AccountKey::Main)?;
    acp.request(
        "initialize",
        json!({"protocolVersion": 1, "clientCapabilities": {}}),
    )
    .map_err(|e| e.to_string())?;
    acp.request("session/list", json!({}))
        .map(|_| ())
        .map_err(|e| e.to_string())
}

/// Đăng xuất qua ACP (`auth.logout` trong `agentCapabilities` của agy). Chỉ gửi lệnh: việc token đã bị xóa
/// được kiểm tra bằng [`account_state`] ở nơi gọi. Xóa cache trạng thái để lần hỏi sau không dùng kết quả cũ.
pub fn logout(key: &AccountKey) -> Result<(), String> {
    // Đăng xuất qua hub (`AuthLogout`) trước; ACP chỉ dùng khi hub không làm được.
    // Hub chỉ phục vụ tài khoản chính: sandbox đăng xuất thẳng qua ACP trong sandbox của nó.
    if key.is_main() {
        if let Ok(client) = crate::agy_account::login_hub_client() {
            if client
                .call("AuthLogout", &json!({}), std::time::Duration::from_secs(30))
                .is_ok()
            {
                invalidate_account_cache_for(key);
                return Ok(());
            }
        }
    }
    let mut acp = AcpProcess::start(key)?;
    acp.request(
        "initialize",
        json!({"protocolVersion": 1, "clientCapabilities": {}}),
    )
    .map_err(|e| e.to_string())?;
    let result = acp.request("logout", json!({})).map_err(|e| e.to_string());
    invalidate_account_cache_for(key);
    result.map(|_| ())
}

#[cfg(test)]
mod tests {
    use super::*;

    // Cache trạng thái ACP theo khóa: bỏ cache của sandbox A không đụng B hay tài khoản chính
    #[test]
    fn account_cache_is_per_key() {
        let a = crate::agy_auth::sandbox_key("t4-acp-a").unwrap();
        let b = crate::agy_auth::sandbox_key("t4-acp-b").unwrap();
        let st = |tier: &str| AccountState {
            logged_in: true,
            tier: tier.to_string(),
        };
        {
            let mut g = ACCOUNT_CACHE.lock().unwrap();
            g.insert(a.clone(), (Instant::now(), st("A")));
            g.insert(b.clone(), (Instant::now(), st("B")));
        }
        // Còn trong TTL thì trả thẳng từ cache, không chạy tiến trình nào
        assert_eq!(account_state_for(&a).unwrap().tier, "A");
        assert_eq!(account_state_for(&b).unwrap().tier, "B");
        invalidate_account_cache_for(&a);
        let g = ACCOUNT_CACHE.lock().unwrap();
        assert!(!g.contains_key(&a));
        assert!(g.contains_key(&b));
    }

    #[test]
    fn tier_name_reads_antigravity_meta() {
        let v = json!({"_meta": {"antigravity": {"tier": {"name": "Google AI Pro", "id": "g1-pro-tier"}}}});
        assert_eq!(tier_name(&v).as_deref(), Some("Google AI Pro"));
    }

    #[test]
    fn tier_name_missing_is_none() {
        assert_eq!(tier_name(&json!({})), None);
        assert_eq!(
            tier_name(&json!({"_meta": {"antigravity": {"tier": {"name": ""}}}})),
            None
        );
    }

    #[test]
    fn hub_user_status_logged_in_reads_email_and_plan() {
        let v = json!({"userStatus": {"email": "a@b.c", "planStatus": {"planInfo": {"planName": "Pro"}}}});
        let s = parse_hub_account_state(&v).unwrap();
        assert!(s.logged_in);
        assert_eq!(s.tier, "Pro");
    }

    #[test]
    fn hub_user_status_logged_out_is_not_an_error() {
        let v = json!({"userStatus": {"cascadeModelConfigData": {"errorMessage": "error getting token source: You are not logged into Antigravity."}}});
        let s = parse_hub_account_state(&v).unwrap();
        assert!(!s.logged_in);
    }

    #[test]
    fn hub_user_status_unknown_shape_falls_back() {
        let v = json!({"userStatus": {}});
        assert!(parse_hub_account_state(&v).is_err());
    }

    #[test]
    fn hub_chat_models_uses_agent_model_sorts_allowlist_and_skips_deprecated() {
        let v = json!({"response": {
            "models": {
                "gemini-4-neon-high": {"displayName": "Gemini 4 Neon (High)", "recommended": true},
                "gemini-2.5-flash": {"displayName": "Gemini 3.5 Flash Lite", "recommended": true},
                "gemini-3.1-flash-lite": {"displayName": "Gemini 3.1 Flash Lite", "recommended": true},
                "gemini-3.8-flash-tiered": {"recommended": true},
                "gemini-4-hydrogen-tiered-high": {"displayName": "Gemini Hydrogen (High)", "recommended": true},
                "gemini-4-hydrogen-sonar": {"recommended": true},
                "gemini-3.1-flash-image": {"displayName": "Gemini 3.1 Flash Image"},
                "gemini-flash-worker-agy": {"displayName": "Gemini Helium (Orchestrator)"},
                "claude-opus-5-5-high": {"displayName": "Claude Opus 5.5 (High)", "recommended": true},
                "tab_flash_lite_preview": {"displayName": "Tab"},
                "gemini-pro-orchestrator": {"displayName": "Orchestrator", "recommended": true},
                "gemini-4-hydrogen-low": {}
            },
            "agentModelSorts": [{
                "displayName": "Recommended",
                "groups": [{
                    "modelIds": [
                        "gemini-4-neon-high",
                        "gemini-4-hydrogen-low",
                        "claude-opus-5-5-high",
                        "gemini-pro-orchestrator"
                    ]
                }]
            }],
            "deprecatedModelIds": {
                "gemini-pro-orchestrator": {"newModelId": "gemini-pro-orchestrator-neon"}
            }
        }});
        let out = hub_chat_models(&v);
        let ids: Vec<&str> = out.iter().map(|(id, _)| id.as_str()).collect();
        assert_eq!(
            ids,
            [
                "gemini-4-hydrogen-low",
                "gemini-4-neon-high",
                "claude-opus-5-5-high",
            ]
        );
        // Thiếu displayName thì dùng id làm tên
        let hydro = out
            .iter()
            .find(|(id, _)| id == "gemini-4-hydrogen-low")
            .unwrap();
        assert_eq!(hydro.1, "gemini-4-hydrogen-low");
    }

    #[test]
    fn hub_chat_models_fallback_filters_non_chat_and_internal_ids() {
        let v = json!({"response": {
            "models": {
                "gemini-4-neon-high": {"displayName": "Gemini 4 Neon (High)"},
                "gemini-3-flash": {"displayName": "Gemini 3 Flash"},
                "gemini-3.5-flash-lite": {"displayName": "Gemini 3.5 Flash Lite"},
                "gemini-3.1-flash-image": {"displayName": "Gemini 3.1 Flash Image"},
                "gemini-4-hydrogen-tiered-high": {"displayName": "Gemini Hydrogen (High)"},
                "gemini-4-hydrogen-sonar": {},
                "gemini-flash-worker-agy": {"displayName": "Gemini Helium (Orchestrator)"},
                "tab_flash_lite_preview": {},
                "claude-opus-5-5-high": {"displayName": "Claude Opus 5.5 (High)"}
            },
            "commandModelIds": ["gemini-3-flash"],
            "imageGenerationModelIds": ["gemini-3.1-flash-image"],
            "mqueryModelIds": ["gemini-3.5-flash-lite"],
            "tieredModelIds": {"flash": ["gemini-4-hydrogen-tiered-high"]}
        }});
        let out = hub_chat_models(&v);
        let ids: Vec<&str> = out.iter().map(|(id, _)| id.as_str()).collect();
        assert_eq!(ids, ["gemini-4-neon-high", "claude-opus-5-5-high"]);
    }

    #[test]
    fn model_version_key_reads_numeric_segments() {
        assert_eq!(model_version_key("claude-opus-5-5-high"), vec![5, 5]);
        assert_eq!(model_version_key("gemini-3.1-flash-lite"), vec![3, 1]);
        assert_eq!(model_version_key("gemini-4-hydrogen-tiered-xhigh"), vec![4]);
        assert!(model_version_key("tab_flash_lite_preview").is_empty());
        assert!(
            model_version_key("gemini-3.8-flash-tiered")
                > model_version_key("gemini-3.1-flash-lite")
        );
    }

    #[test]
    fn hub_chat_models_empty_response_is_empty() {
        assert!(hub_chat_models(&json!({})).is_empty());
    }

    #[test]
    fn disabled_models_are_hidden_from_hub_list() {
        // Model có hậu tố -disabled không được đưa vào danh sách chọn, kể cả khi không có agentModelSorts
        let v = json!({"response": {"models": {
            "gemini-4-neon-high": {"displayName": "Gemini Neon (High)"},
            "gemini-4-neon-disabled": {"displayName": "Gemini Neon"},
            "claude-opus-5-5-disabled": {"displayName": "Claude Opus 5.5"},
        }}});
        let ids: Vec<String> = hub_chat_models(&v).into_iter().map(|(id, _)| id).collect();
        assert_eq!(ids, vec!["gemini-4-neon-high".to_string()]);
    }

    #[test]
    fn disabled_suffix_detection() {
        assert!(is_disabled_model_id("gemini-4-neon-disabled"));
        assert!(is_disabled_model_id(" claude-opus-5-5-disabled "));
        assert!(!is_disabled_model_id("gemini-4-neon-high"));
        assert!(!is_disabled_model_id("gemini-disabled-tester"));
    }
}
