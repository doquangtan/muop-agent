use super::*;

/// Bản ghi hội thoại cuối cùng của transcript, để biết lượt đã trả lời xong hay chưa
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
pub(super) enum LastRecord {
    User,
    Assistant { stop_reason: String },
}

/// Trạng thái nội bộ của lượt chưa trả lời xong. Chỉ dùng trong parser và `apply_live_status`, không gửi ra client.
pub(super) const UNFINISHED_STATUS: &str = "unfinished";
pub(super) const INTERRUPTED_REASON: &str =
    "Lượt trả lời bị gián đoạn: tiến trình Claude CLI đã dừng trước khi hoàn tất (thường do máy chủ khởi động lại).";

fn linked_claude_account(session_id: &str) -> Option<String> {
    crate::infra::store::get_conversation_cli_account(session_id)
        .filter(|r| r.provider == crate::cli_sandbox::CliKind::Claude.provider_key())
        .map(|r| r.account_id)
}

/// Kiểm tra một stream trong `active_streams` có thuộc đúng tài khoản Claude `session_account`
/// hay không (ưu tiên hậu tố `@<account>` trên `stream.model`, sau đó tài khoản liên kết trong DB).
pub(super) fn stream_belongs_to_account(
    stream: &ChatTurnStreamState,
    session_account: Option<&str>,
    linked_account: Option<&str>,
) -> bool {
    if !stream.provider.is_empty() && stream.provider != "claude-cli" {
        return false;
    }
    let target = cli::normalize_account_id(session_account);
    let model_acc = crate::chat::provider::split_account(&stream.model)
        .1
        .and_then(|a| cli::normalize_account_id(Some(a)));
    let stream_acc = model_acc.or_else(|| cli::normalize_account_id(linked_account));
    stream_acc == target
}

/// Có stream đang chạy thuộc đúng `(session_id, account_id)` không (dùng khi chọn session nạp full).
pub(super) fn stream_matches_running(
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
    account_id: Option<&str>,
) -> bool {
    let Some(stream) = active_streams.get(session_id) else {
        return false;
    };
    if !stream.is_running {
        return false;
    }
    let linked = linked_claude_account(session_id);
    stream_belongs_to_account(stream, account_id, linked.as_deref())
}

#[allow(dead_code)]
pub(super) fn apply_live_status(
    session: ConversationSession,
    active_streams: &HashMap<String, ChatTurnStreamState>,
    muop_conversations: &HashSet<String>,
) -> ConversationSession {
    apply_live_status_for(session, active_streams, muop_conversations, None)
}

/// Áp trạng thái đang chạy/gián đoạn theo đúng tài khoản (`None` = Main, `Some(id)` = sandbox).
pub(super) fn apply_live_status_for(
    session: ConversationSession,
    active_streams: &HashMap<String, ChatTurnStreamState>,
    muop_conversations: &HashSet<String>,
    account_id: Option<&str>,
) -> ConversationSession {
    let linked = linked_claude_account(&session.id);
    apply_live_status_for_account(
        session,
        active_streams,
        muop_conversations,
        account_id,
        linked.as_deref(),
    )
}

/// Áp trạng thái đang chạy cho session (Main, không gắn tài khoản sandbox): giữ chữ ký cho test cũ.
#[cfg(test)]
pub(super) fn apply_live_status_at(
    session: ConversationSession,
    active_streams: &HashMap<String, ChatTurnStreamState>,
    muop_conversations: &HashSet<String>,
) -> ConversationSession {
    apply_live_status_for_account(session, active_streams, muop_conversations, None, None)
}

/// Áp trạng thái đang chạy cho session thuộc `account_id`:
/// - chỉ stream thuộc đúng tài khoản (`@<account>` hoặc liên kết DB) mới cho `running` hoặc
///   `awaiting_approval`;
/// - lượt do server này chạy mà chưa xong và không còn stream thuộc đúng tài khoản → `interrupted`;
/// - phiên tương tác (chạy từ terminal/VSCode) chưa xong → giữ `completed`.
pub(super) fn apply_live_status_for_account(
    mut session: ConversationSession,
    active_streams: &HashMap<String, ChatTurnStreamState>,
    muop_conversations: &HashSet<String>,
    account_id: Option<&str>,
    linked_account: Option<&str>,
) -> ConversationSession {
    let target = cli::normalize_account_id(account_id);
    let matching_stream = active_streams
        .get(&session.id)
        .filter(|s| stream_belongs_to_account(s, target, linked_account));
    let running = matching_stream.is_some_and(|s| s.is_running);
    let unfinished = session.status == UNFINISHED_STATUS;
    let muop_driven = muop_conversations.contains(&session.id)
        && cli::normalize_account_id(linked_account) == target;
    // Lượt đã trình kế hoạch (ExitPlanMode) hoặc xin quyền và đang chờ người dùng: stream đã dừng nhưng
    // tiến trình còn sống và yêu cầu duyệt vẫn được giữ trên stream. Đây không phải gián đoạn.
    let awaiting_approval = matching_stream.is_some_and(|s| s.permission_request.is_some());

    if running {
        session.status = "running".to_string();
        session.current_phase = "running".to_string();
        session.is_interrupted = false;
        session.interrupted_reason = None;
    } else {
        if unfinished {
            if muop_driven && !awaiting_approval {
                session.status = "interrupted".to_string();
                session.current_phase = "interrupted".to_string();
                session.is_interrupted = true;
                session.interrupted_reason = Some(INTERRUPTED_REASON.to_string());
            } else {
                session.status = "completed".to_string();
                session.current_phase = "completed".to_string();
            }
        }
        for lane in session.subagent_lanes.iter_mut() {
            if lane.status == "running" {
                lane.status = "interrupted".to_string();
                lane.current_phase = "interrupted".to_string();
            }
        }
    }
    session
}

#[cfg(test)]
mod unfinished_turn_tests {
    use super::*;

    const USER: &str = r#"{"type":"user","timestamp":"2020-01-01T00:00:00.000Z","message":{"role":"user","content":"hi"}}"#;
    const ANSWER_END: &str = r#"{"type":"assistant","timestamp":"2020-01-01T00:00:01.000Z","message":{"id":"m1","role":"assistant","model":"claude-haiku-5-5","content":[{"type":"text","text":"ok"}],"stop_reason":"end_turn","usage":{"input_tokens":1,"output_tokens":1}}}"#;
    const WAIT_TOOL: &str = r#"{"type":"assistant","timestamp":"2020-01-01T00:00:01.000Z","message":{"id":"m1","role":"assistant","model":"claude-haiku-5-5","content":[{"type":"text","text":"ok"}],"stop_reason":"tool_use","usage":{"input_tokens":1,"output_tokens":1}}}"#;
    const LOCAL_OUTPUT: &str = r#"{"type":"user","timestamp":"2020-01-01T00:00:02.000Z","message":{"role":"user","content":"<local-command-stdout>ok</local-command-stdout>"}}"#;

    fn parse(name: &str, lines: &[&str]) -> ConversationSession {
        let dir = std::env::temp_dir().join(format!("muop-unfinished-test-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join(format!("{name}.jsonl"));
        fs::write(&path, lines.join("\n")).unwrap();
        parse_session_file(&path, false).expect("parse session")
    }

    fn muop_set(ids: &[&str]) -> HashSet<String> {
        ids.iter().map(|s| s.to_string()).collect()
    }

    fn live_stream(cid: &str) -> HashMap<String, ChatTurnStreamState> {
        let mut m = HashMap::new();
        m.insert(
            cid.to_string(),
            ChatTurnStreamState {
                conversation_id: cid.to_string(),
                project_path: String::new(),
                user_prompt: String::new(),
                streaming_text: String::new(),
                is_running: true,
                active_step_type: "recovered".to_string(),
                started_at: String::new(),
                error: String::new(),
                thinking_text: String::new(),
                thinking_tokens: 0,
                awaiting_answer: false,
                verification_url: String::new(),
                permission_request: None,
                background_tasks: Vec::new(),
                ..Default::default()
            },
        );
        m
    }

    #[test]
    fn muop_prompt_without_stream_is_interrupted_even_if_just_written() {
        // Không còn stream nghĩa là tiến trình đã dừng, không chờ theo thời gian ghi file
        let s = parse("prompt_recent", &[USER]);
        let out = apply_live_status_at(s, &HashMap::new(), &muop_set(&["prompt_recent"]));
        assert_eq!(out.status, "interrupted");
        assert!(out.is_interrupted);
        assert!(out.interrupted_reason.is_some());
    }

    #[test]
    fn muop_prompt_without_answer_is_interrupted() {
        let s = parse("prompt_old", &[USER]);
        let out = apply_live_status_at(s, &HashMap::new(), &muop_set(&["prompt_old"]));
        assert_eq!(out.status, "interrupted");
        assert!(out.is_interrupted);
        assert!(out.interrupted_reason.is_some());
    }

    #[test]
    fn interactive_unfinished_turn_is_not_flagged() {
        // Phiên không do muop chạy (terminal/VSCode): không được gắn interrupted dù transcript dở dang
        let s = parse("interactive", &[USER]);
        let out = apply_live_status_at(s, &HashMap::new(), &HashSet::new());
        assert_eq!(out.status, "completed");
        assert!(!out.is_interrupted);
    }

    #[test]
    fn answered_turn_is_completed() {
        let s = parse("answered", &[USER, ANSWER_END]);
        let out = apply_live_status_at(s, &HashMap::new(), &muop_set(&["answered"]));
        assert_eq!(out.status, "completed");
        assert!(!out.is_interrupted);
    }

    #[test]
    fn muop_turn_waiting_for_tool_result_is_interrupted() {
        let s = parse("waiting_tool", &[USER, WAIT_TOOL]);
        let out = apply_live_status_at(s, &HashMap::new(), &muop_set(&["waiting_tool"]));
        assert_eq!(out.status, "interrupted");
        assert!(out.is_interrupted);
    }

    #[test]
    fn slash_command_output_is_not_an_unfinished_turn() {
        let s = parse("local_output", &[USER, ANSWER_END, LOCAL_OUTPUT]);
        let out = apply_live_status_at(s, &HashMap::new(), &muop_set(&["local_output"]));
        assert_eq!(out.status, "completed");
        assert!(!out.is_interrupted);
    }

    #[test]
    fn turn_awaiting_plan_approval_is_not_interrupted() {
        // Stream đã dừng nhưng còn yêu cầu duyệt kế hoạch: lượt không được gắn interrupted
        let s = parse("awaiting_plan", &[USER, WAIT_TOOL]);
        let mut streams = live_stream("awaiting_plan");
        let st = streams.get_mut("awaiting_plan").unwrap();
        st.is_running = false;
        st.active_step_type = "done".to_string();
        st.permission_request = Some(crate::models::PermissionRequest {
            request_id: "req-plan".to_string(),
            tool_name: "ExitPlanMode".to_string(),
            input: serde_json::json!({"plan": "# Kế hoạch"}),
            created_at: String::new(),
        });
        let out = apply_live_status_at(s, &streams, &muop_set(&["awaiting_plan"]));
        assert_eq!(out.status, "completed");
        assert!(!out.is_interrupted);
        assert!(out.interrupted_reason.is_none());
    }

    #[test]
    fn turn_without_approval_request_still_interrupted_after_stream_stops() {
        // Không có yêu cầu duyệt nào: stream dừng mà lượt chưa xong vẫn là gián đoạn (hành vi cũ)
        let s = parse("stopped_no_approval", &[USER, WAIT_TOOL]);
        let mut streams = live_stream("stopped_no_approval");
        streams.get_mut("stopped_no_approval").unwrap().is_running = false;
        let out = apply_live_status_at(s, &streams, &muop_set(&["stopped_no_approval"]));
        assert_eq!(out.status, "interrupted");
        assert!(out.is_interrupted);
    }

    #[test]
    fn live_stream_keeps_unfinished_turn_running() {
        let s = parse("live_stream", &[USER]);
        let streams = live_stream("live_stream");
        let out = apply_live_status_at(s, &streams, &muop_set(&["live_stream"]));
        assert_eq!(out.status, "running");
        assert!(!out.is_interrupted);
    }

    #[test]
    fn sandbox_stream_only_marks_matching_account_running() {
        let s_main = parse("same_cid", &[USER]);
        let s_sb = parse("same_cid", &[USER]);
        let mut streams = live_stream("same_cid");
        streams.get_mut("same_cid").unwrap().provider = "claude-cli".to_string();
        streams.get_mut("same_cid").unwrap().model =
            "claude-cli:claude-sonnet-5-5@sb-work123456".to_string();

        let out_sb = apply_live_status_for_account(
            s_sb,
            &streams,
            &muop_set(&["same_cid"]),
            Some("sb-work123456"),
            Some("sb-work123456"),
        );
        assert_eq!(out_sb.status, "running");
        assert!(!out_sb.is_interrupted);

        // Main cùng session id KHÔNG được gắn running hoặc interrupted từ stream/DB của sandbox
        let out_main = apply_live_status_for_account(
            s_main,
            &streams,
            &muop_set(&["same_cid"]),
            None,
            Some("sb-work123456"),
        );
        assert_eq!(out_main.status, "completed");
        assert!(!out_main.is_interrupted);
    }

    #[test]
    fn recovered_sandbox_stream_uses_linked_account_and_isolates_interrupted() {
        // Stream nhận lại sau restart có model rỗng, liên kết DB gắn sb-work123456
        let s_sb_live = parse("rec_cid", &[USER]);
        let s_main_live = parse("rec_cid", &[USER]);
        let mut streams = live_stream("rec_cid");
        streams.get_mut("rec_cid").unwrap().provider = "claude-cli".to_string();

        let out_sb = apply_live_status_for_account(
            s_sb_live,
            &streams,
            &muop_set(&["rec_cid"]),
            Some("sb-work123456"),
            Some("sb-work123456"),
        );
        assert_eq!(out_sb.status, "running");

        let out_main = apply_live_status_for_account(
            s_main_live,
            &streams,
            &muop_set(&["rec_cid"]),
            None,
            Some("sb-work123456"),
        );
        assert_eq!(out_main.status, "completed");

        // Khi tiến trình sandbox dừng (không còn stream): chỉ sandbox bị interrupted, Main giữ completed
        let s_sb_dead = parse("rec_cid", &[USER]);
        let s_main_dead = parse("rec_cid", &[USER]);
        let out_sb_dead = apply_live_status_for_account(
            s_sb_dead,
            &HashMap::new(),
            &muop_set(&["rec_cid"]),
            Some("sb-work123456"),
            Some("sb-work123456"),
        );
        assert_eq!(out_sb_dead.status, "interrupted");
        assert!(out_sb_dead.is_interrupted);

        let out_main_dead = apply_live_status_for_account(
            s_main_dead,
            &HashMap::new(),
            &muop_set(&["rec_cid"]),
            None,
            Some("sb-work123456"),
        );
        assert_eq!(out_main_dead.status, "completed");
        assert!(!out_main_dead.is_interrupted);
    }
}
