use super::*;
use crate::cli_sandbox::CliKind;

/// Một trang bước lịch sử Claude kèm `cliAccountId` (`""` = Main; `"sb-..."` = sandbox).
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClaudeStepsPageWithAccount {
    #[serde(flatten)]
    pub page: SessionStepsPageResponse,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub cli_account_id: String,
}

fn collect_on_disk_keys_in_root(
    projects_root: &Path,
    account_id: Option<&str>,
    files: &[(PathBuf, (u64, u64))],
    out: &mut HashSet<String>,
) {
    for (path, _) in files {
        if let Some(id) = session_id_of(path) {
            out.insert(index_key_in_root(projects_root, &id, account_id));
        }
        if let Ok(entries) = fs::read_dir(subagent_dir(path)) {
            for entry in entries.flatten() {
                let sub_path = entry.path();
                if sub_path.extension().and_then(|e| e.to_str()) != Some("jsonl") {
                    continue;
                }
                if let Some(sub_id) = session_id_of(&sub_path) {
                    out.insert(index_key_in_root(projects_root, &sub_id, account_id));
                }
            }
        }
    }
}

fn scan_files_in_root(
    projects_root: &Path,
    account_id: Option<&str>,
    files: Vec<(PathBuf, (u64, u64))>,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Vec<ConversationSession> {
    let effective = cli::normalize_account_id(account_id)
        .map(str::to_string)
        .or_else(|| infer_account_id(projects_root));
    let muop = crate::infra::store::claude_muop_conversations();
    let metas: Vec<(PathBuf, (u64, u64), ConversationSession, usize)> = files
        .iter()
        .filter_map(|(path, fp)| {
            load_meta_in_root(projects_root, path, *fp, effective.as_deref())
                .map(|(s, c)| (path.clone(), *fp, s, c))
        })
        .filter(|m| m.3 > 0)
        .collect();
    let newest = metas
        .iter()
        .max_by(|a, b| a.2.updated_at.cmp(&b.2.updated_at))
        .map(|m| m.0.clone());

    metas
        .into_iter()
        .map(|(path, fp, session, _)| {
            let running = stream_matches_running(&session.id, active_streams, effective.as_deref());
            let full = running || newest.as_ref() == Some(&path);
            let session = if full {
                load_full_in_root(projects_root, &path, fp, effective.as_deref()).unwrap_or(session)
            } else {
                session
            };
            apply_live_status_for(session, active_streams, &muop, effective.as_deref())
        })
        .collect()
}

/// Danh sách session Claude Code của tài khoản chính Main (đã áp trạng thái đang chạy từ active_streams).
/// Metadata lấy từ SQLite; chỉ session đang chạy và session mới nhất được nạp đầy đủ bước.
/// Khi prune chỉ mục, giữ lại khóa của mọi gốc sandbox đang đăng ký để không xóa nhầm chỉ mục sandbox.
pub fn scan_sessions(
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Vec<ConversationSession> {
    let main_root = projects_dir();
    let files = list_session_files_in_root(&main_root);
    let mut on_disk: HashSet<String> = HashSet::new();
    collect_on_disk_keys_in_root(&main_root, None, &files, &mut on_disk);
    for root in crate::scanner::cli_roots(CliKind::Claude) {
        if root.is_main() || root.root == main_root {
            continue;
        }
        let sb_files = list_session_files_in_root(&root.root);
        collect_on_disk_keys_in_root(
            &root.root,
            root.account_id.as_deref(),
            &sb_files,
            &mut on_disk,
        );
    }
    crate::infra::store::transcript_meta_prune("claude", &on_disk);
    scan_files_in_root(&main_root, None, files, active_streams)
}

/// Danh sách session Claude Code tại đúng gốc `root` (không prune chỉ mục của các gốc khác).
/// Gốc không tồn tại trả về rỗng, không lỗi.
#[allow(dead_code)] // điểm móc TODO(CL3) trong scanner/list.rs
pub fn scan_sessions_in_root(
    root: &Path,
    active_streams: &HashMap<String, ChatTurnStreamState>,
    account_id: Option<&str>,
) -> Vec<ConversationSession> {
    if !root.is_dir() {
        return Vec::new();
    }
    let files = list_session_files_in_root(root);
    scan_files_in_root(root, account_id, files, active_streams)
}

/// Như [`scan_sessions_in_root`] nhưng bọc thêm `cliAccountId` cho từng session.
#[allow(dead_code)]
pub fn scan_sessions_in_root_with_account(
    root: &Path,
    active_streams: &HashMap<String, ChatTurnStreamState>,
    account_id: Option<&str>,
) -> Vec<crate::scanner::ScannedSessionWithAccount> {
    let effective = cli::normalize_account_id(account_id)
        .map(str::to_string)
        .or_else(|| infer_account_id(root))
        .unwrap_or_default();
    scan_sessions_in_root(root, active_streams, account_id)
        .into_iter()
        .map(|session| crate::scanner::ScannedSessionWithAccount {
            session,
            agy_account_id: String::new(),
            cli_account_id: effective.clone(),
        })
        .collect()
}

/// Danh sách session Claude Code theo tài khoản (`None` = Main, `Some(id)` = sandbox).
#[allow(dead_code)]
pub fn scan_sessions_for(
    account: Option<&str>,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Vec<ConversationSession> {
    match cli::normalize_account_id(account) {
        None => scan_sessions(active_streams),
        Some(id) => match projects_dir_for(Some(id)) {
            Some(root) => scan_sessions_in_root(&root, active_streams, Some(id)),
            None => Vec::new(),
        },
    }
}

/// Chi tiết một session của Main (với tối đa `SNAPSHOT_STEP_LIMIT` step cuối)
pub fn get_session(
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ConversationSession> {
    get_session_in_root_for(&projects_dir(), None, session_id, active_streams)
}

/// Chi tiết một session Claude Code tại đúng gốc `root` (suy `account_id` từ `root`).
#[allow(dead_code)] // điểm móc TODO(CL3) trong scanner/detail.rs
pub fn get_session_in_root(
    root: &Path,
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ConversationSession> {
    get_session_in_root_for(root, None, session_id, active_streams)
}

/// Chi tiết một session Claude Code tại đúng gốc `root` với `account_id` tường minh.
pub fn get_session_in_root_for(
    root: &Path,
    account_id: Option<&str>,
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ConversationSession> {
    let path = find_session_file_in_root(root, session_id)?;
    let fp = fingerprint(&path)?;
    let effective = cli::normalize_account_id(account_id)
        .map(str::to_string)
        .or_else(|| infer_account_id(root));
    let muop = crate::infra::store::claude_muop_conversations();
    load_full_in_root(root, &path, fp, effective.as_deref())
        .map(|s| apply_live_status_for(s, active_streams, &muop, effective.as_deref()))
}

/// Chi tiết một session Claude Code tại đúng gốc `root` kèm `cliAccountId`.
#[allow(dead_code)]
pub fn get_session_in_root_with_account(
    root: &Path,
    account_id: Option<&str>,
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<crate::scanner::ScannedSessionWithAccount> {
    let effective = cli::normalize_account_id(account_id)
        .map(str::to_string)
        .or_else(|| infer_account_id(root))
        .unwrap_or_default();
    let session = get_session_in_root_for(root, account_id, session_id, active_streams)?;
    Some(crate::scanner::ScannedSessionWithAccount {
        session,
        agy_account_id: String::new(),
        cli_account_id: effective,
    })
}

/// Chi tiết một session Claude Code theo tài khoản (`None` = Main, `Some(id)` = sandbox).
#[allow(dead_code)]
pub fn get_session_for(
    account: Option<&str>,
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ConversationSession> {
    let root = projects_dir_for(account)?;
    get_session_in_root_for(&root, account, session_id, active_streams)
}

/// Phân trang step của Main theo cùng quy ước với Antigravity: lấy `limit` step ngay trước `before_step`.
/// Đọc theo chỉ mục SQLite, không parse cả file.
pub fn get_steps_page(
    session_id: &str,
    before_step: Option<usize>,
    limit: usize,
) -> Option<SessionStepsPageResponse> {
    get_steps_page_in_root_for(&projects_dir(), None, session_id, before_step, limit)
}

/// Phân trang step tại đúng gốc `root` (suy `account_id` từ `root`).
#[allow(dead_code)] // điểm móc TODO(CL3) trong scanner/detail.rs
pub fn get_steps_page_in_root(
    root: &Path,
    session_id: &str,
    before_step: Option<usize>,
    limit: usize,
) -> Option<SessionStepsPageResponse> {
    get_steps_page_in_root_for(root, None, session_id, before_step, limit)
}

/// Phân trang step tại đúng gốc `root` với `account_id` tường minh.
pub fn get_steps_page_in_root_for(
    root: &Path,
    account_id: Option<&str>,
    session_id: &str,
    before_step: Option<usize>,
    limit: usize,
) -> Option<SessionStepsPageResponse> {
    let path = find_session_file_in_root(root, session_id)?;
    let effective = cli::normalize_account_id(account_id)
        .map(str::to_string)
        .or_else(|| infer_account_id(root));
    steps_page_in_root(root, &path, before_step, limit, effective.as_deref())
}

/// Phân trang step tại đúng gốc `root` kèm `cliAccountId`.
#[allow(dead_code)]
pub fn get_steps_page_in_root_with_account(
    root: &Path,
    account_id: Option<&str>,
    session_id: &str,
    before_step: Option<usize>,
    limit: usize,
) -> Option<ClaudeStepsPageWithAccount> {
    let effective = cli::normalize_account_id(account_id)
        .map(str::to_string)
        .or_else(|| infer_account_id(root))
        .unwrap_or_default();
    let page = get_steps_page_in_root_for(root, account_id, session_id, before_step, limit)?;
    Some(ClaudeStepsPageWithAccount {
        page,
        cli_account_id: effective,
    })
}

/// Phân trang step theo tài khoản (`None` = Main, `Some(id)` = sandbox).
#[allow(dead_code)]
pub fn get_steps_page_for(
    account: Option<&str>,
    session_id: &str,
    before_step: Option<usize>,
    limit: usize,
) -> Option<SessionStepsPageResponse> {
    let root = projects_dir_for(account)?;
    get_steps_page_in_root_for(&root, account, session_id, before_step, limit)
}

/// Phân trang step tự dò gốc (ưu tiên tài khoản liên kết, rồi Main và sandbox).
#[allow(dead_code)]
pub fn get_steps_page_any_root(
    session_id: &str,
    before_step: Option<usize>,
    limit: usize,
) -> Option<SessionStepsPageResponse> {
    let (root, _) = resolve_root_of(session_id)?;
    get_steps_page_in_root_for(
        &root.root,
        root.account_id.as_deref(),
        session_id,
        before_step,
        limit,
    )
}
