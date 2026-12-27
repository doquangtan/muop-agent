use super::*;

/// Mã tài khoản agy của từng session trong `sessions` (`""` = Main hoặc provider khác).
/// Chỉ có gốc Main (chưa có tài khoản sandbox): không tra đĩa gì thêm, giữ nguyên chi phí cũ.
fn resolve_account_ids(sessions: &[ConversationSession]) -> Vec<String> {
    let roots = all_agy_roots();
    if roots.len() <= 1 {
        return vec![String::new(); sessions.len()];
    }
    sessions
        .iter()
        .map(|s| {
            if s.source != "agy" {
                return String::new();
            }
            let linked = crate::infra::store::get_conversation_agy_account(&s.id);
            resolve_agy_root_in(&roots, &s.id, linked.as_deref())
                .map(|r| r.account_id)
                .unwrap_or_default()
        })
        .collect()
}

fn summarize_with_accounts<'a>(
    sessions: impl Iterator<Item = (&'a ConversationSession, String)>,
    streams: &HashMap<String, ChatTurnStreamState>,
) -> Vec<crate::models::SessionSummary> {
    // Một truy vấn cho cả danh sách, thay vì một truy vấn mỗi conversation
    let pinned = crate::infra::store::pinned_conversation_ids();
    sessions
        .map(|(s, agy_account_id)| crate::models::SessionSummary {
            id: s.id.clone(),
            title: s.title.clone(),
            created_at: s.created_at.clone(),
            updated_at: s.updated_at.clone(),
            status: s.status.clone(),
            current_phase: s.current_phase.clone(),
            project_name: s.project_name.clone(),
            project_path: s.project_path.clone(),
            source: s.source.clone(),
            context_tokens: s.context_tokens,
            context_model: s.context_model.clone(),
            selected_model: crate::infra::store::conversation_model(&s.id).unwrap_or_default(),
            pinned: pinned.contains(&s.id),
            is_running: s.status == "running"
                || streams
                    .values()
                    .any(|st| st.is_running && st.conversation_id == s.id),
            is_interrupted: s.is_interrupted,
            files_count: s.files_touched.len(),
            // PlanArtifactInfo chứa cả nội dung tài liệu, chỉ gửi trong room.
            pending_plans: Vec::new(),
            agy_account_id,
        })
        .collect()
}

/// Tóm tắt các session (không kèm steps/lanes/files) để gửi `sessions:list`.
/// `agyAccountId` được tra theo gốc agy chứa conversation (rỗng = Main).
pub fn summarize_sessions(
    sessions: &[ConversationSession],
    streams: &HashMap<String, ChatTurnStreamState>,
) -> Vec<crate::models::SessionSummary> {
    let accounts = resolve_account_ids(sessions);
    summarize_with_accounts(sessions.iter().zip(accounts), streams)
}

/// Như [`summarize_sessions`] nhưng dùng đúng `agyAccountId` mà lần quét đã xác định
/// (không phải tra lại từng conversation).
pub fn summarize_scanned_sessions(
    scanned: &[ScannedSessionWithAccount],
    streams: &HashMap<String, ChatTurnStreamState>,
) -> Vec<crate::models::SessionSummary> {
    summarize_with_accounts(
        scanned
            .iter()
            .map(|s| (&s.session, s.agy_account_id.clone())),
        streams,
    )
}

/// Metadata chung: project, model, máy chủ (dùng cho `meta:update`)
pub fn build_meta(sessions: &[ConversationSession]) -> crate::models::MetaPayload {
    crate::models::MetaPayload {
        projects: discover_projects(sessions),
        available_models: default_models(),
        agy_sandbox_models: agy_sandbox_models()
            .into_iter()
            .map(|t| crate::models::AgySandboxModelsDto {
                account_id: t.account_id,
                label: t.label,
                model_ids: t.models.into_iter().map(|m| m.id).collect(),
            })
            .collect(),
        effort_levels: crate::claude::code::effort_levels(),
        model_labels: model_labels(),
        model_context_limits: crate::infra::store::context_limits(),
        hostname: detect_hostname(),
        lan_ips: detect_lan_ips(),
        port: DEFAULT_PORT,
        timestamp: Utc::now().to_rfc3339(),
        workspace_root: crate::setup::configured_workspace(),
        home_dir: crate::infra::paths::home_dir().display().to_string(),
    }
}

#[cfg(test)]
mod sandbox_account_tests {
    use super::*;

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "muop-summary-{tag}-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write_session(root: &AgyRoot, id: &str, text: &str, project: &str) {
        let path = root.transcript_path(id);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(
            path,
            format!(
                "{{\"step_index\":0,\"source\":\"USER\",\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"{text}\",\"created_at\":\"2026-12-20T10:00:00Z\"}}\n"
            ),
        )
        .unwrap();
        let db = root.summary_db_path();
        let conn = Connection::open(&db).unwrap();
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS conversation_summaries (conversation_id TEXT PRIMARY KEY, title TEXT, workspace_uris TEXT, status TEXT, parent_conversation_id TEXT, agent_name TEXT);",
        )
        .unwrap();
        conn.execute(
            "INSERT INTO conversation_summaries VALUES (?1, ?2, ?3, 'completed', '', '')",
            rusqlite::params![id, text, format!("[\"file://{project}\"]")],
        )
        .unwrap();
    }

    #[test]
    fn sandbox_sessions_appear_in_list_with_their_account_id_and_main_is_empty() {
        let base = temp_dir("list");
        let main = AgyRoot::sandbox("", base.join("main/.gemini/antigravity"));
        let sb = AgyRoot::sandbox("sb-work", base.join("sb-work/.gemini/antigravity"));
        let gone = AgyRoot::sandbox("sb-gone", base.join("gone/.gemini/antigravity"));
        write_session(&main, "main-1", "from main", "/tmp/p-main");
        write_session(&sb, "sb-1", "from sandbox", "/tmp/p-sb");
        let roots = vec![main, sb, gone];

        let summaries =
            super::super::transcript_index::with_test_index_db(base.join("idx.db"), || {
                super::super::meta_db::with_test_summary_cache_dir(base.join("cache"), || {
                    let scanned =
                        scan_agy_sessions_in_roots(&roots, &HashMap::new(), None, 100, true);
                    summarize_scanned_sessions(&scanned, &HashMap::new())
                })
            });

        assert_eq!(summaries.len(), 2);
        let main_s = summaries.iter().find(|s| s.id == "main-1").unwrap();
        assert_eq!(main_s.agy_account_id, "");
        let sb_s = summaries.iter().find(|s| s.id == "sb-1").unwrap();
        assert_eq!(sb_s.agy_account_id, "sb-work");
        assert_eq!(sb_s.project_path, "/tmp/p-sb");

        // JSON gửi cho client mang `agyAccountId` (camelCase); Main là chuỗi rỗng
        let json = serde_json::to_value(&summaries).unwrap();
        assert!(json
            .as_array()
            .unwrap()
            .iter()
            .any(|v| v["id"] == "sb-1" && v["agyAccountId"] == "sb-work"));
        assert!(json
            .as_array()
            .unwrap()
            .iter()
            .any(|v| v["id"] == "main-1" && v["agyAccountId"] == ""));
    }
}
