pub mod agy_auth;
pub mod agy_sandbox;
pub mod asr;
pub mod chat;
pub mod claude;
pub mod claude_auth;
pub mod cli_sandbox;
pub mod codex;
pub mod delegation;
pub mod deletion;
pub mod desktop;
pub mod docker;
pub mod files;
pub mod git;
pub mod local_auth;
pub mod lsp;
pub mod mcp;
pub mod meta;
pub mod models;
pub mod openapi;
pub mod opencode;
pub mod permissions;
pub mod plans;
pub mod processes;
pub mod projects;
pub mod proxy;
pub mod quota;
pub mod screen;
pub mod sessions;
pub mod setup;
pub mod sftp;
pub mod ssh;
pub mod system_toggles;
pub mod telegram;
pub mod trash;
pub mod update;
pub mod verify_job;
pub mod wake;
pub mod zalobot;

use crate::chat::AppState;
use axum::{
    routing::{get, patch, post, put},
    Router,
};

/// Giữ phản hồi của /api/ai-questions/answer. Câu trả lời là dữ liệu riêng
/// của room, không gửi qua handler cũ đang phát cho toàn namespace.
async fn answer_in_conversation(
    axum::extract::State(state): axum::extract::State<AppState>,
    body: axum::body::Bytes,
) -> (axum::http::StatusCode, axum::Json<serde_json::Value>) {
    use axum::{http::StatusCode, Json};
    use serde_json::json;

    let Ok(req) = serde_json::from_slice::<crate::models::AIQuestionResponse>(&body) else {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": "JSON không hợp lệ"})),
        );
    };
    let answered = state.ai_questions.lock().ok().and_then(|mut map| {
        map.iter_mut().find_map(|(cid, items)| {
            let question = items.iter_mut().find(|q| q.id == req.question_id)?;
            question.answer = Some(req.answer.clone());
            question.answered_at = Some(chrono::Utc::now().to_rfc3339());
            question.is_pending = false;
            Some((cid.clone(), question.clone()))
        })
    });
    if let Some((cid, question)) = answered {
        state.emit_to_conversation(&cid, "ai-question:answered", json!(question));
    }
    (
        StatusCode::OK,
        Json(json!({"ok": true, "questionId": req.question_id, "answer": req.answer})),
    )
}

/// Toàn bộ route REST của server (state được gắn ở main)
pub fn router() -> Router<AppState> {
    Router::new()
        .route("/api/sessions", get(sessions::handle_sessions_list))
        .route("/api/meta", get(meta::handle_meta))
        .route("/api/permissions/status", get(permissions::handle_status))
        .route(
            "/api/permissions/request",
            post(permissions::handle_request),
        )
        .route("/api/permissions/open", post(permissions::handle_open))
        .nest("/api/desktop", desktop::router())
        .route(
            "/api/screen/authorize-pointer",
            post(screen::handle_screen_authorize_pointer),
        )
        .route("/api/screen/status", get(screen::handle_screen_status))
        .route(
            "/api/screen/uinput-status",
            get(screen::handle_screen_uinput_status),
        )
        .route("/api/screen/screens", get(screen::handle_screen_list))
        .route("/api/screen/windows", get(screen::handle_screen_windows))
        .route("/api/screen/start", post(screen::handle_screen_start))
        .route("/api/screen/select", post(screen::handle_screen_select))
        .route("/api/screen/stop", post(screen::handle_screen_stop))
        .route("/api/screen/resume", post(screen::handle_screen_resume))
        .route(
            "/api/screen/wake-display",
            post(screen::handle_screen_wake_display),
        )
        .route("/api/screen/toggle", post(screen::handle_screen_toggle))
        .route(
            "/api/screen/displays",
            get(screen::handle_screen_displays).post(screen::handle_screen_displays_set),
        )
        .route(
            "/api/screen/enable-control",
            post(screen::handle_screen_enable_control),
        )
        .route("/api/screen/capture", post(screen::handle_screen_capture))
        .route("/api/screen/input", post(screen::handle_screen_input))
        .route("/api/screen/frame", get(screen::handle_screen_frame))
        .route("/api/screen/stream", get(screen::handle_screen_stream))
        .route("/api/screen/tiles", get(screen::handle_screen_tiles))
        .route("/api/server/shutdown", post(screen::handle_server_shutdown))
        .route("/api/server/restart", post(screen::handle_server_restart))
        .route(
            "/api/server/system-toggles",
            get(system_toggles::handle_get_system_toggles)
                .post(system_toggles::handle_set_system_toggle),
        )
        .route("/api/wake/info", get(wake::handle_wake_info))
        .route("/api/wake", post(wake::handle_wake_send))
        .route("/api/update/status", get(update::handle_update_status))
        .route("/api/update/check", post(update::handle_update_check))
        .route("/api/update/download", post(update::handle_update_download))
        .route("/api/update/cancel", post(update::handle_update_cancel))
        .route("/api/update/apply", post(update::handle_update_apply))
        .route(
            "/api/update/config",
            get(update::handle_update_config_get).post(update::handle_update_config_set),
        )
        .route("/api/streams", get(meta::handle_streams))
        .route("/api/quota", get(quota::handle_quota_all))
        .route("/api/quota/overview", get(quota::handle_quota_overview))
        .route("/api/quota/agy", get(quota::handle_quota_agy))
        .route("/api/quota/claude", get(quota::handle_quota_claude))
        .route("/api/quota/codex", get(quota::handle_quota_codex))
        .route("/api/opencode/status", get(opencode::status))
        .route(
            "/api/opencode/config",
            get(opencode::config).put(opencode::save),
        )
        .route("/api/opencode/config/validate", post(opencode::validate))
        .route("/api/opencode/models", get(opencode::models))
        .route(
            "/api/codex/auth/status",
            get(codex::handle_codex_auth_status),
        )
        .route(
            "/api/codex/auth/login/start",
            post(codex::handle_codex_login_start),
        )
        .route(
            "/api/codex/auth/login/cancel",
            post(codex::handle_codex_login_cancel),
        )
        .route(
            "/api/codex/auth/start",
            post(codex::handle_codex_login_start),
        )
        .route(
            "/api/codex/auth/cancel",
            post(codex::handle_codex_login_cancel),
        )
        .route("/api/codex/auth/logout", post(codex::handle_codex_logout))
        .route(
            "/api/codex/sandbox",
            get(cli_sandbox::handle_codex_sandbox_availability),
        )
        .route(
            "/api/codex/sandbox/accounts",
            get(cli_sandbox::handle_codex_sandbox_accounts_list)
                .post(cli_sandbox::handle_codex_sandbox_account_create),
        )
        .route(
            "/api/codex/sandbox/accounts/:id",
            patch(cli_sandbox::handle_codex_sandbox_account_update)
                .delete(cli_sandbox::handle_codex_sandbox_account_delete),
        )
        .route("/api/session", get(sessions::handle_session_detail))
        .route("/api/session/detail", get(sessions::handle_session_detail))
        .route(
            "/api/conversation/sync",
            get(crate::conversation_sync::handle_sync),
        )
        .route("/api/session/steps", get(sessions::handle_session_steps))
        .route("/api/session/share", get(sessions::handle_session_share))
        .route(
            "/api/session/context",
            get(sessions::handle_session_context),
        )
        .route("/ping", get(meta::handle_ping))
        .route("/health", get(meta::handle_ping))
        .route("/api/ping", get(meta::handle_ping))
        .route("/api/openapi.json", get(openapi::handle_openapi_json))
        .route("/openapi.json", get(openapi::handle_openapi_json))
        .route("/api/swagger.json", get(openapi::handle_openapi_json))
        .route("/api/chat/send", post(chat::handle_chat_send))
        .route("/api/asr/status", get(asr::handle_asr_status))
        .route("/api/asr/download", post(asr::handle_asr_download))
        .route("/api/asr/language", post(asr::handle_asr_language))
        .route("/api/asr/transcribe", post(asr::handle_asr_transcribe))
        .route("/api/asr/files/:name", get(asr::handle_asr_model_file))
        .route("/api/chat/message-status", get(chat::handle_message_status))
        .route("/api/chat/handoff", post(chat::handle_chat_handoff))
        .route("/api/chat/stop", post(chat::handle_chat_stop))
        .route("/api/chat/permission", post(chat::handle_chat_permission))
        .route("/api/chat/plan/answer", post(chat::handle_chat_plan_answer))
        .route(
            "/api/settings/permission",
            get(chat::handle_permission_mode_get).post(chat::handle_permission_mode_set),
        )
        .route("/api/chat/attachment", get(chat::handle_chat_attachment))
        .route(
            "/api/chat/retry/cancel",
            post(chat::handle_chat_retry_cancel),
        )
        .route(
            "/api/chat/schedule",
            post(chat::handle_chat_schedule_create),
        )
        .route(
            "/api/chat/schedule/cancel",
            post(chat::handle_chat_schedule_cancel),
        )
        .route(
            "/api/chat/retry/confirm",
            post(chat::handle_chat_retry_confirm),
        )
        .route(
            "/api/chat/retry/dismiss",
            post(chat::handle_chat_retry_dismiss),
        )
        .route(
            "/api/chat/retry/send-now",
            post(chat::handle_chat_retry_send_now),
        )
        .route(
            "/api/chat/retry/config",
            get(chat::handle_chat_retry_config_get).post(chat::handle_chat_retry_config_save),
        )
        .route(
            "/api/chat/retry/state",
            get(chat::handle_chat_retry_state_get),
        )
        .route(
            "/api/agy/auth/status",
            get(agy_auth::handle_agy_auth_status),
        )
        .route("/api/agy/auth/check", post(agy_auth::handle_agy_auth_check))
        .route(
            "/api/agy/auth/logout",
            post(agy_auth::handle_agy_auth_logout),
        )
        .route(
            "/api/agy/auth/login/start",
            post(agy_auth::handle_agy_login_start),
        )
        .route(
            "/api/agy/auth/login/submit",
            post(agy_auth::handle_agy_login_submit),
        )
        .route(
            "/api/agy/auth/login/cancel",
            post(agy_auth::handle_agy_login_cancel),
        )
        .route(
            "/api/agy/verification/recheck",
            post(agy_auth::handle_agy_verification_recheck),
        )
        .route(
            "/api/agy/sandbox",
            get(agy_sandbox::handle_agy_sandbox_availability),
        )
        .route(
            "/api/agy/sandbox/accounts",
            get(agy_sandbox::handle_agy_sandbox_accounts_list)
                .post(agy_sandbox::handle_agy_sandbox_account_create),
        )
        .route(
            "/api/agy/sandbox/accounts/:id",
            patch(agy_sandbox::handle_agy_sandbox_account_rename)
                .delete(agy_sandbox::handle_agy_sandbox_account_delete),
        )
        .route(
            "/api/agy/sandbox/accounts/:id/auth/status",
            get(agy_auth::handle_agy_sandbox_auth_status),
        )
        .route(
            "/api/agy/sandbox/accounts/:id/auth/login/start",
            post(agy_auth::handle_agy_sandbox_login_start),
        )
        .route(
            "/api/agy/sandbox/accounts/:id/auth/login/submit",
            post(agy_auth::handle_agy_sandbox_login_submit),
        )
        .route(
            "/api/agy/sandbox/accounts/:id/auth/login/cancel",
            post(agy_auth::handle_agy_sandbox_login_cancel),
        )
        .route(
            "/api/agy/sandbox/accounts/:id/auth/logout",
            post(agy_auth::handle_agy_sandbox_logout),
        )
        .route(
            "/api/agy/sandbox/accounts/:id/verification/recheck",
            post(agy_auth::handle_agy_sandbox_verification_recheck),
        )
        .route(
            "/api/conversation/agy-account",
            get(agy_sandbox::handle_conversation_agy_account_get)
                .put(agy_sandbox::handle_conversation_agy_account_set),
        )
        .route(
            "/api/conversation/cli-account",
            get(chat::handle_conversation_cli_account_get)
                .put(chat::handle_conversation_cli_account_set),
        )
        .route(
            "/api/claude/auth/status",
            get(claude_auth::handle_claude_auth_status),
        )
        .route(
            "/api/claude/auth/logout",
            post(claude_auth::handle_claude_auth_logout),
        )
        .route(
            "/api/claude/auth/login/start",
            post(claude_auth::handle_claude_login_start),
        )
        .route(
            "/api/claude/auth/login/submit",
            post(claude_auth::handle_claude_login_submit),
        )
        .route(
            "/api/claude/auth/login/cancel",
            post(claude_auth::handle_claude_login_cancel),
        )
        .route(
            "/api/claude/auth/start",
            post(claude_auth::handle_claude_login_start),
        )
        .route(
            "/api/claude/auth/submit",
            post(claude_auth::handle_claude_login_submit),
        )
        .route(
            "/api/claude/auth/cancel",
            post(claude_auth::handle_claude_login_cancel),
        )
        .route(
            "/api/claude/sandbox",
            get(cli_sandbox::handle_claude_sandbox_availability),
        )
        .route(
            "/api/claude/sandbox/accounts",
            get(cli_sandbox::handle_claude_sandbox_accounts_list)
                .post(cli_sandbox::handle_claude_sandbox_account_create),
        )
        .route(
            "/api/claude/sandbox/accounts/:id",
            patch(cli_sandbox::handle_claude_sandbox_account_update)
                .delete(cli_sandbox::handle_claude_sandbox_account_delete),
        )
        .route("/api/setup/status", get(setup::handle_setup_status))
        .route("/api/setup/install", post(setup::handle_setup_install))
        .route("/api/setup/select", post(setup::handle_setup_select))
        .route("/api/setup/workspace", post(setup::handle_setup_workspace))
        .route("/api/setup/tool-path", post(setup::handle_setup_tool_path))
        .route("/api/setup/complete", post(setup::handle_setup_complete))
        .route(
            "/api/setup/ssh/configure",
            post(setup::handle_setup_ssh_configure),
        )
        .route("/api/setup/ssh/auto", post(setup::handle_setup_ssh_auto))
        .route(
            "/api/setup/ssh/verify",
            post(setup::handle_setup_ssh_verify),
        )
        .route("/api/ssh/hosts", get(ssh::handle_ssh_hosts_list))
        .route("/api/ssh/sessions", get(ssh::handle_ssh_sessions_list))
        .route("/api/ssh/hosts/save", post(ssh::handle_ssh_host_save))
        .route("/api/ssh/hosts/delete", post(ssh::handle_ssh_host_delete))
        .route("/api/ssh/exec", post(ssh::handle_ssh_exec))
        // Job kiểm tra (verify) cho tool MCP; route mới, không đổi route khác
        .route("/api/verify/start", post(verify_job::handle_start))
        .route("/api/verify/status", get(verify_job::handle_status))
        .route("/api/verify/cancel", post(verify_job::handle_cancel))
        // Điều phối đa model (PM Mode & Delegation)
        .route(
            "/api/delegation/settings",
            get(delegation::handle_get_settings).put(delegation::handle_set_settings),
        )
        .route(
            "/api/delegation/models",
            get(delegation::handle_list_models),
        )
        .route("/api/delegation/quota", get(delegation::handle_quota_get))
        .route(
            "/api/delegation/pm-mode",
            get(delegation::handle_pm_mode_get).put(delegation::handle_pm_mode_set),
        )
        .route("/api/delegation/start", post(delegation::handle_start))
        .route("/api/delegation/reply", post(delegation::handle_reply))
        .route("/api/delegation/status", get(delegation::handle_status))
        .route("/api/delegation/wait", get(delegation::handle_wait))
        .route("/api/delegation/list", get(delegation::handle_list))
        .route(
            "/api/subagent/detail",
            get(delegation::handle_subagent_detail),
        )
        .route("/api/delegation/events", get(delegation::handle_events))
        .route("/api/delegation/cancel", post(delegation::handle_cancel))
        .route(
            "/api/delegation/plan",
            get(delegation::handle_plan_get).post(delegation::handle_plan_submit),
        )
        .route(
            "/api/delegation/plan/approve",
            post(delegation::handle_plan_approve),
        )
        .route(
            "/api/delegation/plan/reject",
            post(delegation::handle_plan_reject),
        )
        .route(
            "/api/delegation/plan/cancel",
            post(delegation::handle_plan_cancel),
        )
        .route(
            "/api/delegation/plan/task-model",
            put(delegation::handle_plan_task_model),
        )
        .route(
            "/api/delegation/plan/task-note",
            post(delegation::handle_plan_task_note),
        )
        .route(
            "/api/delegation/plan/request-revision",
            post(delegation::handle_plan_request_revision),
        )
        .route(
            "/api/delegation/plan/edit",
            post(delegation::handle_plan_edit),
        )
        .route(
            "/api/delegation/plan/add-task",
            post(delegation::handle_plan_add_task),
        )
        .route(
            "/api/delegation/plan/edit-task",
            post(delegation::handle_plan_edit_task),
        )
        .route(
            "/api/delegation/task/skip",
            post(delegation::handle_task_skip),
        )
        .route(
            "/api/delegation/coordinator/switch",
            post(delegation::handle_coordinator_switch),
        )
        .route(
            "/api/delegation/plan/verify-report",
            post(delegation::handle_plan_verify_report),
        )
        .route(
            "/api/lsp/settings",
            get(lsp::handle_lsp_settings_get).post(lsp::handle_lsp_settings_set),
        )
        .route("/api/code/fold", get(lsp::handle_code_fold))
        .route("/api/code/symbols", get(lsp::handle_code_symbols))
        .route("/api/code/definition", post(lsp::handle_code_definition))
        .route("/api/code/references", post(lsp::handle_code_references))
        .route("/api/code/hover", post(lsp::handle_code_hover))
        .route("/api/code/tokens", get(lsp::handle_code_tokens))
        // Zalo Bot: cấu hình (token, URL, webhook, chọn user) và endpoint Zalo gọi tới
        .route("/api/zalobot/state", get(zalobot::handle_zalobot_state))
        .route("/api/zalobot/config", post(zalobot::handle_zalobot_config))
        .route(
            "/api/zalobot/bot/refresh",
            post(zalobot::handle_zalobot_bot_refresh),
        )
        .route(
            "/api/zalobot/webhook/set",
            post(zalobot::handle_zalobot_set_webhook),
        )
        .route(
            "/api/zalobot/users/allow",
            post(zalobot::handle_zalobot_allow),
        )
        .route("/api/zalobot/events", get(zalobot::handle_zalobot_events))
        .route(
            "/api/zalobot/webhook",
            post(zalobot::handle_zalobot_webhook),
        )
        // Telegram Bot: cấu hình (token, URL, webhook, người dùng được phép) và endpoint Telegram gọi tới
        .route("/api/telegram/state", get(telegram::handle_telegram_state))
        .route(
            "/api/telegram/config",
            post(telegram::handle_telegram_config),
        )
        .route(
            "/api/telegram/bot/refresh",
            post(telegram::handle_telegram_bot_refresh),
        )
        .route(
            "/api/telegram/webhook/set",
            post(telegram::handle_telegram_set_webhook),
        )
        .route(
            "/api/telegram/users/allow",
            post(telegram::handle_telegram_allow),
        )
        .route(
            "/api/telegram/events",
            get(telegram::handle_telegram_events),
        )
        .route(
            "/api/telegram/webhook",
            post(telegram::handle_telegram_webhook),
        )
        // Task manager: danh sách tiến trình (CPU/RAM) và dừng tiến trình trên máy SSH đã lưu
        .route("/api/processes", get(processes::handle_processes_snapshot))
        .route(
            "/api/processes/kill",
            post(processes::handle_processes_kill),
        )
        .route(
            "/api/docker/sessions",
            get(docker::handle_docker_sessions_list),
        )
        .route(
            "/api/docker/sessions/open",
            post(docker::handle_docker_session_open),
        )
        .route(
            "/api/docker/sessions/scan",
            post(docker::handle_docker_session_scan),
        )
        .route(
            "/api/docker/sessions/action",
            post(docker::handle_docker_session_action),
        )
        .route(
            "/api/docker/sessions/close",
            post(docker::handle_docker_session_close),
        )
        .route("/api/sftp/open", post(sftp::handle_sftp_open))
        .route("/api/sftp/local", post(sftp::handle_sftp_local_open))
        .route("/api/sftp/close", post(sftp::handle_sftp_close))
        .route("/api/sftp/list", post(sftp::handle_sftp_list))
        .route("/api/sftp/op", post(sftp::handle_sftp_op))
        .route("/api/sftp/upload", post(sftp::handle_sftp_upload))
        .route("/api/sftp/read", post(sftp::handle_sftp_read))
        .route(
            "/api/sftp/download/prepare",
            post(sftp::handle_sftp_download_prepare),
        )
        .route(
            "/api/sftp/download/:id",
            get(sftp::handle_sftp_download_get),
        )
        .route(
            "/api/conversation/model",
            get(models::handle_conversation_model_get).post(models::handle_conversation_model_set),
        )
        .route(
            "/api/conversation/title",
            post(sessions::handle_conversation_title_set),
        )
        .route(
            "/api/conversation/pin",
            get(sessions::handle_conversation_pin_get).post(sessions::handle_conversation_pin_set),
        )
        .route(
            "/api/model/context-limit",
            post(models::handle_model_context_limit_set),
        )
        .route("/api/project/create", post(projects::handle_project_create))
        .route(
            "/api/project/pin",
            get(projects::handle_project_pin_get).post(projects::handle_project_pin_set),
        )
        .route("/api/project/delete", post(deletion::handle_project_delete))
        .route(
            "/api/conversation/delete",
            post(deletion::handle_conversation_delete),
        )
        .route(
            "/api/conversation/clean",
            post(deletion::handle_conversation_clean),
        )
        .route("/api/trash", get(trash::handle_trash_list))
        .route("/api/trash/restore", post(trash::handle_trash_restore))
        .route("/api/trash/purge", post(trash::handle_trash_purge))
        .route("/api/trash/purge-all", post(trash::handle_trash_purge_all))
        .route("/api/project/agents", get(projects::handle_project_agents))
        .route(
            "/api/claude/extensions",
            get(projects::handle_claude_extensions),
        )
        // Tool MCP của máy này cho menu "/" của app
        .route("/api/mcp/tools", get(mcp::handle_mcp_tools))
        .route("/api/git/push", post(git::handle_git_push))
        .route("/api/git/history", get(git::handle_git_history))
        .route(
            "/api/git/commit",
            get(git::handle_git_commit).post(git::handle_git_commit_create),
        )
        .route(
            "/api/git/status",
            get(crate::git::status::handle_git_status),
        )
        .route("/api/plan/pending", get(plans::handle_plan_pending))
        .route("/api/plan/action", post(plans::handle_plan_action))
        .route("/api/files/list", get(files::handle_files_list))
        .route("/api/files/read", get(files::handle_file_read))
        .route(
            "/api/files/write",
            post(files::handle_file_write).layer(axum::extract::DefaultBodyLimit::max(
                crate::files::ops::MAX_WRITE_BODY_BYTES,
            )),
        )
        .route("/api/files/create", post(files::handle_file_create))
        .route("/api/files/rename", post(files::handle_file_rename))
        .route("/api/files/delete", post(files::handle_file_delete))
        .route("/api/files/download", get(files::handle_file_download))
        .route(
            "/api/files/lines",
            get(crate::files::lines::handle_file_lines),
        )
        .route("/api/claude/pending", get(claude::handle_claude_pending))
        .route("/api/claude/respond", post(claude::handle_claude_respond))
        .route("/api/ai-questions", get(claude::handle_ai_questions))
        .route("/api/ai-questions/answer", post(answer_in_conversation))
        // 3 tuyến ghép cặp Lớp 3 (6 số OTP local + dẫn xuất Key_X -> Edge_Token)
        .route(
            "/api/local-auth/status",
            get(local_auth::handle_local_auth_status),
        )
        .route(
            "/api/local-auth/challenge",
            post(local_auth::handle_local_auth_challenge),
        )
        .route(
            "/api/local-auth/verify",
            post(local_auth::handle_local_auth_verify),
        )
}

/// Các route quản trị nhạy cảm CHỈ gắn trên cổng local/LAN, TUYỆT ĐỐI KHÔNG gắn trên internal tunnel router!
pub fn local_admin_router() -> Router<AppState> {
    Router::new()
        .route("/api/proxy/status", get(proxy::handle_proxy_status))
        .route(
            "/api/proxy/login/start",
            post(proxy::handle_proxy_login_start),
        )
        .route(
            "/api/proxy/login/poll",
            post(proxy::handle_proxy_login_poll),
        )
        .route("/api/proxy/toggle", post(proxy::handle_proxy_toggle))
        .route("/api/proxy/logout", post(proxy::handle_proxy_logout))
        .route(
            "/api/local-auth/pending",
            get(local_auth::handle_local_pending_otp),
        )
        .route(
            "/api/local-auth/challenge/reject",
            post(local_auth::handle_local_reject_otp),
        )
        .route(
            "/api/local-auth/devices",
            get(local_auth::handle_local_list_devices),
        )
        .route(
            "/api/local-auth/devices/revoke",
            post(local_auth::handle_local_revoke_device),
        )
        .route(
            "/api/local-auth/rotate-key",
            post(local_auth::handle_local_rotate_key),
        )
}
