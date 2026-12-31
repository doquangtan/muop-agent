//! Đặc tả OpenAPI 3.0.3 (Swagger) cho toàn bộ REST API và sự kiện Socket.IO của `muop-agent-server`.
//! Endpoint: `GET /api/openapi.json` (và alias `/openapi.json`, `/api/swagger.json`).

use crate::scanner;
use axum::{http::HeaderMap, response::IntoResponse, Json};
use serde_json::{json, Map, Value};

/// Trả về tài liệu OpenAPI 3.0.3 hoàn chỉnh, tự điền URL máy chủ theo header `Host` và LAN IP.
pub async fn handle_openapi_json(headers: HeaderMap) -> impl IntoResponse {
    let host = headers
        .get(axum::http::header::HOST)
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    Json(build_openapi_spec(host.as_deref()))
}

pub fn build_openapi_spec(request_host: Option<&str>) -> Value {
    let port = scanner::listen_port();
    let mut servers = Vec::new();
    if let Some(h) = request_host {
        let url = if h.starts_with("http://") || h.starts_with("https://") {
            h.to_string()
        } else {
            format!("http://{h}")
        };
        servers.push(json!({
            "url": url,
            "description": "Máy chủ hiện tại (theo Host header)"
        }));
    }
    for ip in scanner::detect_lan_ips() {
        let url = format!("http://{ip}:{port}");
        if !servers
            .iter()
            .any(|s| s.get("url").and_then(Value::as_str) == Some(url.as_str()))
        {
            servers.push(json!({
                "url": url,
                "description": "Địa chỉ LAN"
            }));
        }
    }
    let local_url = format!("http://127.0.0.1:{port}");
    if !servers
        .iter()
        .any(|s| s.get("url").and_then(Value::as_str) == Some(local_url.as_str()))
    {
        servers.push(json!({
            "url": local_url,
            "description": "Localhost"
        }));
    }

    let mut paths = Map::new();

    // --- 1. Meta & Health ---
    add_path(
        &mut paths,
        "/ping",
        "get",
        op(
            "Meta & Health",
            "pingRoot",
            "Kiểm tra máy chủ hoạt động",
            "Trả về trạng thái sống của Rust Server, hostname, LAN IPs và cổng lắng nghe.",
            vec![],
            None,
            json_ok_schema(schema_ref("PingResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/health",
        "get",
        op(
            "Meta & Health",
            "healthCheck",
            "Kiểm tra sức khỏe máy chủ",
            "Alias của /ping.",
            vec![],
            None,
            json_ok_schema(schema_ref("PingResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/ping",
        "get",
        op(
            "Meta & Health",
            "apiPing",
            "Kiểm tra máy chủ (/api/ping)",
            "Alias của /ping.",
            vec![],
            None,
            json_ok_schema(schema_ref("PingResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/openapi.json",
        "get",
        op(
            "Meta & Health",
            "getOpenApiSpec",
            "Tải đặc tả OpenAPI 3.0.3 (JSON)",
            "Trả về toàn bộ tài liệu OpenAPI/Swagger của muop-agent-server.",
            vec![],
            None,
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(&mut paths, "/api/meta", "get", op(
        "Meta & Health",
        "getMeta",
        "Lấy metadata workspace, model và môi trường",
        "Trả về danh sách projects, availableModels, effortLevels, modelLabels, modelContextLimits, hostname, lanIps.",
        vec![],
        None,
        json_ok_schema(schema_ref("MetaPayload")),
    ));
    add_path(
        &mut paths,
        "/api/streams",
        "get",
        op(
            "Meta & Health",
            "getActiveStreams",
            "Danh sách các lượt chat đang chạy",
            "Trả về map activeStreams theo conversationId.",
            vec![],
            None,
            json_ok_schema(json!({
                "type": "object",
                "properties": {
                    "activeStreams": { "type": "object", "additionalProperties": { "$ref": "#/components/schemas/ChatTurnStreamState" } }
                }
            })),
        ),
    );
    add_path(
        &mut paths,
        "/api/quota",
        "get",
        op(
            "Meta & Health",
            "getQuotaAll",
            "Lấy quota của agy, claude và codex",
            "Đọc song song quota Antigravity, Claude Code và Codex. Mỗi provider là một QuotaReport; nguồn lỗi thì groups rỗng và error ghi lý do.",
            vec![],
            None,
            json_ok_schema(schema_ref("QuotaSnapshot")),
        ),
    );
    add_path(
        &mut paths,
        "/api/quota/overview",
        "get",
        op(
            "Meta & Health",
            "getQuotaOverview",
            "Tổng quan quota của mọi CLI và tài khoản (Main + Sandbox)",
            "Trả danh sách quota (5h và tuần nếu có) của tất cả các CLI (Antigravity, Claude Code, Codex) và mọi tài khoản Main/Sandbox đang quản lý. Đọc nhanh từ DB/RAM, không chạy subprocess CLI.",
            vec![q_param(
                "refresh",
                "boolean",
                false,
                "true: xóa bộ nhớ đệm đọc quota trước khi đọc lại",
            )],
            None,
            json_ok_schema(schema_ref("QuotaOverviewResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/quota/agy",
        "get",
        op(
            "Meta & Health",
            "getQuotaAgy",
            "Lấy quota Antigravity (agy)",
            "Đọc quota agy từ hub/SQLite.",
            vec![],
            None,
            json_ok_schema(schema_ref("QuotaReport")),
        ),
    );
    add_path(
        &mut paths,
        "/api/quota/claude",
        "get",
        op(
            "Meta & Health",
            "getQuotaClaude",
            "Lấy quota Claude Code",
            "Đọc quota Claude Code CLI.",
            vec![],
            None,
            json_ok_schema(schema_ref("QuotaReport")),
        ),
    );

    add_path(
        &mut paths,
        "/api/quota/codex",
        "get",
        op(
            "Meta & Health",
            "getQuotaCodex",
            "Lấy quota Codex (ChatGPT)",
            "Hạn mức 5 giờ và tuần đọc từ `account/rateLimits/read` của codex app-server. Không có dữ liệu thì groups rỗng và error ghi lý do.",
            vec![],
            None,
            json_ok_schema(schema_ref("QuotaReport")),
        ),
    );

    // --- 2. Sessions & History ---
    add_path(
        &mut paths,
        "/api/sessions",
        "get",
        op(
            "Sessions & History",
            "listSessions",
            "Danh sách tóm tắt các conversation",
            "Trả về tối đa 500 SessionSummary (không kèm steps, files, lanes).",
            vec![],
            None,
            json_ok_schema(json!({
                "type": "object",
                "properties": {
                    "sessions": { "type": "array", "items": schema_ref("SessionSummary") }
                }
            })),
        ),
    );
    add_path(&mut paths, "/api/session", "get", op(
        "Sessions & History",
        "getSession",
        "Chi tiết một conversation",
        "Trả về ConversationSession (tối đa 100 steps gần nhất, subagentLanes, filesTouched, contextTokens).",
        vec![q_param("id", "string", true, "ID của conversation")],
        None,
        json_ok_schema(schema_ref("ConversationSession")),
    ));
    add_path(
        &mut paths,
        "/api/session/detail",
        "get",
        op(
            "Sessions & History",
            "getSessionDetail",
            "Chi tiết conversation (alias)",
            "Alias của GET /api/session?id=...",
            vec![q_param("id", "string", true, "ID của conversation")],
            None,
            json_ok_schema(schema_ref("ConversationSession")),
        ),
    );
    add_path(
        &mut paths,
        "/api/session/context",
        "get",
        op(
            "Sessions & History",
            "getSessionContext",
            "Phân rã cửa sổ ngữ cảnh của conversation",
            "Tổng token, giới hạn và từng thành phần (system prompt, tool, MCP, skill, bộ nhớ, tin nhắn) giống lệnh /context. Claude: số liệu thật từ CLI (mất ~2 giây). agy/Codex: tổng token thật, thành phần ước tính (estimated=true).",
            vec![
                q_param("id", "string", true, "ID của conversation"),
                q_param("refresh", "boolean", false, "true: bỏ bộ nhớ đệm, tính lại"),
            ],
            None,
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/session/steps",
        "get",
        op(
            "Sessions & History",
            "getSessionSteps",
            "Phân trang lịch sử steps cũ hơn",
            "Lấy limit bước (mặc định 50) nằm trước stepIndex before_step.",
            vec![
                q_param("id", "string", true, "ID conversation"),
                q_param(
                    "before_step",
                    "integer",
                    false,
                    "Chỉ số bước mốc (conversation thường)",
                ),
                q_param(
                    "before_at",
                    "string",
                    false,
                    "Mốc thời gian ISO 8601 (conversation thuộc chuỗi nhiều thành viên)",
                ),
                q_param("limit", "integer", false, "Số bước mỗi trang (mặc định 50)"),
            ],
            None,
            json_ok_schema(schema_ref("SessionStepsPageResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/conversation/sync",
        "get",
        op(
            "Sessions & History",
            "getConversationSync",
            "Đọc một trang của đợt đồng bộ đã chốt bởi conversation:watch",
            "Dùng `syncId` từ ACK của socket `conversation:watch`. Chế độ `latest` trả trang cuối, `delta` trả các thay đổi sau cursor đến hết `throughCursor`. Lặp theo `nextPageToken` đến khi `hasMore` = false; trang cuối kèm `session` (metadata, không steps) và `stream` tại mốc đã chốt. `syncId` hết hạn thì trả errorCode `sync_expired`: đăng ký lại bằng cursor đã áp dụng.",
            vec![
                q_param("syncId", "string", true, "Mã đợt đồng bộ từ ACK của conversation:watch"),
                q_param("pageToken", "string", false, "Mã trang tiếp theo (nextPageToken của trang trước)"),
            ],
            None,
            json_ok_schema(schema_ref("ConversationSyncPage")),
        ),
    );
    add_path(
        &mut paths,
        "/api/session/share",
        "get",
        op(
            "Sessions & History",
            "getSessionShare",
            "Đọc lịch sử chia sẻ tiến tới theo trang",
            "Đọc từ from_step tiến dần về mới nhất để agent/model đọc lại ngữ cảnh.",
            vec![
                q_param("id", "string", true, "ID conversation"),
                q_param("from_step", "integer", false, "Step bắt đầu (mặc định 0)"),
                q_param("page", "integer", false, "Số trang (từ 0)"),
                q_param(
                    "limit",
                    "integer",
                    false,
                    "Kích thước trang (mặc định 50, tối đa 100)",
                ),
            ],
            None,
            json_ok_schema(schema_ref("SessionShareResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/conversation/model",
        "get",
        op(
            "Sessions & History",
            "getConversationModel",
            "Lấy model đã lưu của conversation",
            "Đọc model đang gắn cho conversation trong SQLite.",
            vec![q_param("id", "string", true, "ID conversation")],
            None,
            json_ok_schema(json!({
                "type": "object",
                "properties": {
                    "conversationId": { "type": "string" },
                    "model": { "type": "string" }
                }
            })),
        ),
    );
    add_path(
        &mut paths,
        "/api/conversation/pin",
        "get",
        op(
            "Sessions & History",
            "getConversationPin",
            "Trạng thái ghim của conversation",
            "Đọc conversation có đang được ghim trong project không (lưu trong SQLite của máy chủ).",
            vec![q_param("id", "string", true, "ID conversation")],
            None,
            json_ok_schema(json!({
                "type": "object",
                "properties": {
                    "conversationId": { "type": "string" },
                    "pinned": { "type": "boolean" }
                }
            })),
        ),
    );
    add_path(
        &mut paths,
        "/api/conversation/title",
        "post",
        op(
            "Sessions & History",
            "setConversationTitle",
            "Đổi tiêu đề cuộc trò chuyện",
            "Lưu tiêu đề một dòng trên máy chủ và đồng bộ qua sessions:list.",
            vec![],
            Some(json_body(
                json!({
                    "type": "object",
                    "required": ["conversationId", "title"],
                    "properties": {
                        "conversationId": { "type": "string" },
                        "title": { "type": "string" }
                    }
                }),
                json!({ "conversationId": "conv-123", "title": "Kế hoạch" }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/conversation/pin",
        "post",
        op(
            "Sessions & History",
            "setConversationPin",
            "Ghim hoặc bỏ ghim conversation",
            "Ghim/bỏ ghim conversation trong project. Lưu trên máy chủ nên mọi client thấy cùng trạng thái; server phát lại sessions:list sau khi ghi.",
            vec![],
            Some(json_body(
                json!({
                    "type": "object",
                    "required": ["conversationId", "pinned"],
                    "properties": {
                        "conversationId": { "type": "string" },
                        "pinned": { "type": "boolean" }
                    }
                }),
                json!({ "conversationId": "conv-123", "pinned": true }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/conversation/model",
        "post",
        op(
            "Sessions & History",
            "setConversationModel",
            "Lưu model cho conversation",
            "Gắn model mặc định cho một conversation.",
            vec![],
            Some(json_body(
                json!({
                    "type": "object",
                    "required": ["conversationId", "model"],
                    "properties": {
                        "conversationId": { "type": "string" },
                        "model": { "type": "string" }
                    }
                }),
                json!({ "conversationId": "conv-123", "model": "claude-cli:claude-sonnet-4-5" }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/model/context-limit",
        "post",
        op(
            "Sessions & History",
            "setModelContextLimit",
            "Đặt giới hạn context thủ công cho model",
            "Lưu giới hạn token context vào SQLite với nguồn manual.",
            vec![],
            Some(json_body(
                json!({
                    "type": "object",
                    "required": ["model", "limit"],
                    "properties": {
                        "model": { "type": "string" },
                        "limit": { "type": "integer", "minimum": 1 }
                    }
                }),
                json!({ "model": "claude-cli:claude-sonnet-4-5", "limit": 1000000 }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );

    // --- 3. Chat & Scheduling ---
    add_path(&mut paths, "/api/chat/send", "post", op(
        "Chat & Scheduling",
        "chatSend",
        "Gửi prompt tới AI Agent (agy hoặc claude-cli)",
        "Khởi chạy một lượt xử lý bất đồng bộ. Tiến độ stream và bước thật đến qua room `conversation:<rootId>` (socket `conversation:watch`), không qua kênh chung. Để conversationId rỗng sẽ tạo hội thoại mới. Gửi kèm `clientMessageId` (mỗi ý định gửi một mã): gửi lại cùng mã không tạo lượt trùng. Phản hồi có `status`: `accepted` (đã nhận, có thể chưa có conversationId), `pending`/`unknown` (chỉ tra cứu bằng GET /api/chat/message-status), `failed` (chắc chắn chưa chạy, gửi lại cùng mã được).",
        vec![],
        Some(json_body(
            schema_ref("ChatSendRequest"),
            json!({
                "prompt": "Kiểm tra trạng thái git và giải thích kiến trúc server",
                "projectPath": "/home/john/Documents/muop-ecosystem/muop-agent",
                "conversationId": "",
                "agentName": "Coordinator",
                "model": "claude-cli:claude-sonnet-4-5",
                "images": []
            }),
        )),
        json_ok_schema(schema_ref("ChatSendResponse")),
    ));
    add_path(
        &mut paths,
        "/api/chat/message-status",
        "get",
        op(
            "Chat & Scheduling",
            "getChatMessageStatus",
            "Tra cứu kết quả gửi của một clientMessageId",
            "Chỉ đọc, không khởi chạy lượt. Dùng khi mất phản hồi, reconnect hoặc mở lại app. `wait` (ms, tối đa 10000) chờ một lần đến khi trạng thái hết ở dạng đang xử lý. Không polling.",
            vec![
                q_param("clientMessageId", "string", true, "Mã tin nhắn do app tạo"),
                q_param("wait", "integer", false, "Thời gian chờ tối đa (ms)"),
            ],
            None,
            json_ok_schema(schema_ref("ChatSendResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/chat/stop",
        "post",
        op(
            "Chat & Scheduling",
            "chatStop",
            "Dừng khẩn cấp lượt chat đang chạy",
            "Hủy lượt xử lý đang chạy của conversation.",
            vec![],
            Some(json_body(
                schema_ref("ConversationIdRequest"),
                json!({ "conversationId": "conv-123" }),
            )),
            json_ok_schema(json!({
                "type": "object",
                "properties": { "ok": { "type": "boolean" }, "stopped": { "type": "boolean" } }
            })),
        ),
    );
    add_path(
        &mut paths,
        "/api/chat/attachment",
        "get",
        op(
            "Chat & Scheduling",
            "getChatAttachment",
            "Tải ảnh đính kèm trong lịch sử chat",
            "Ảnh tệp theo path, ảnh Claude theo cid + uuid + i, ảnh Codex theo cid + codex + i.",
            vec![
                q_param("path", "string", false, "Đường dẫn ảnh upload (agy)"),
                q_param("cid", "string", false, "Session ID (Claude hoặc Codex)"),
                q_param("codex", "string", false, "Khóa ảnh trong rollout Codex"),
                q_param("uuid", "string", false, "UUID bước user (Claude)"),
                q_param("i", "integer", false, "Chỉ số ảnh"),
            ],
            None,
            binary_ok("image/*"),
        ),
    );
    add_path(
        &mut paths,
        "/api/chat/permission",
        "post",
        op(
            "Chat & Scheduling",
            "answerChatPermission",
            "Trả lời yêu cầu cấp quyền dùng tool (Claude)",
            "Cho phép (allow) hoặc từ chối (deny) tool request đang chờ.",
            vec![],
            Some(json_body(
                schema_ref("ChatPermissionRequest"),
                json!({
                    "conversationId": "conv-123",
                    "requestId": "req-1",
                    "behavior": "allow",
                    "message": ""
                }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/settings/permission",
        "get",
        op(
            "Chat & Scheduling",
            "getPermissionMode",
            "Xem chế độ quyền hiện tại của provider",
            "Provider: claude hoặc agy.",
            vec![q_param("provider", "string", true, "claude hoặc agy")],
            None,
            json_ok_schema(schema_ref("PermissionModeResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/settings/permission",
        "post",
        op(
            "Chat & Scheduling",
            "setPermissionMode",
            "Đổi chế độ quyền cho provider (claude)",
            "Đặt mode full hoặc ask cho Claude.",
            vec![],
            Some(json_body(
                json!({
                    "type": "object",
                    "required": ["provider", "mode"],
                    "properties": {
                        "provider": { "type": "string", "enum": ["claude"] },
                        "mode": { "type": "string" }
                    }
                }),
                json!({ "provider": "claude", "mode": "ask" }),
            )),
            json_ok_schema(schema_ref("PermissionModeResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/chat/schedule",
        "post",
        op(
            "Chat & Scheduling",
            "scheduleChatSend",
            "Hẹn giờ gửi tin nhắn (lưu SQLite)",
            "delaySeconds từ 1 đến 604800 (7 ngày), prompt tối đa 8000 ký tự.",
            vec![],
            Some(json_body(
                schema_ref("ChatScheduleRequest"),
                json!({
                    "conversationId": "conv-123",
                    "projectPath": "/path/to/project",
                    "model": "claude-cli:claude-sonnet-4-5",
                    "agentName": "Coordinator",
                    "prompt": "Tiếp tục kiểm tra test",
                    "delaySeconds": 300
                }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/chat/schedule/cancel",
        "post",
        op(
            "Chat & Scheduling",
            "cancelScheduledSend",
            "Hủy lịch hẹn gửi tin",
            "Hủy lịch theo id.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["id"], "properties": { "id": { "type": "string" } } }),
                json!({ "id": "sched-1" }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/chat/retry/confirm",
        "post",
        op(
            "Chat & Scheduling",
            "confirmRetry",
            "Xác nhận hẹn gửi lại lượt bị rate-limit",
            "Có thể bật autoRetry cho các lần sau.",
            vec![],
            Some(json_body(
                json!({
                    "type": "object",
                    "required": ["conversationId"],
                    "properties": {
                        "conversationId": { "type": "string" },
                        "autoRetry": { "type": "boolean" }
                    }
                }),
                json!({ "conversationId": "conv-123", "autoRetry": false }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/chat/retry/dismiss",
        "post",
        op(
            "Chat & Scheduling",
            "dismissRetry",
            "Bỏ qua quyết định retry đang chờ",
            "Đóng thẻ hỏi retry cho conversation.",
            vec![],
            Some(json_body(
                schema_ref("ConversationIdRequest"),
                json!({ "conversationId": "conv-123" }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/chat/retry/cancel",
        "post",
        op(
            "Chat & Scheduling",
            "cancelRetry",
            "Hủy lịch tự gửi lại đang đếm ngược",
            "Hủy bộ đếm ngược retry sau rate limit.",
            vec![],
            Some(json_body(
                schema_ref("ConversationIdRequest"),
                json!({ "conversationId": "conv-123" }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/chat/retry/send-now",
        "post",
        op(
            "Chat & Scheduling",
            "retrySendNow",
            "Gửi ngay lịch retry không đợi hết giờ",
            "Chạy ngay lượt retry đang chờ.",
            vec![],
            Some(json_body(
                schema_ref("ConversationIdRequest"),
                json!({ "conversationId": "conv-123" }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/chat/retry/config",
        "get",
        op(
            "Chat & Scheduling",
            "getRetryConfig",
            "Đọc cấu hình tự gửi lại của conversation",
            "Trả về RetryConfigDto.",
            vec![q_param("id", "string", true, "ID conversation")],
            None,
            json_ok_schema(schema_ref("RetryConfigDto")),
        ),
    );
    add_path(
        &mut paths,
        "/api/chat/retry/config",
        "post",
        op(
            "Chat & Scheduling",
            "saveRetryConfig",
            "Lưu cấu hình tự gửi lại của conversation",
            "Áp dụng ngay cho lịch đang chờ.",
            vec![],
            Some(json_body(
                schema_ref("RetryConfigDto"),
                json!({
                    "conversationId": "conv-123",
                    "enabled": true,
                    "prompt": "",
                    "maxAttempts": 8,
                    "intervalMinutes": 5,
                    "useQuotaReset": true
                }),
            )),
            json_ok_schema(schema_ref("RetryConfigDto")),
        ),
    );
    add_path(
        &mut paths,
        "/api/chat/retry/state",
        "get",
        op(
            "Chat & Scheduling",
            "getRetryState",
            "Đọc trạng thái retry và hẹn giờ hiện tại",
            "Dùng để đối soát sau khi thao tác từ client.",
            vec![q_param("id", "string", false, "ID conversation (tùy chọn)")],
            None,
            json_ok_schema(json!({ "type": "object" })),
        ),
    );

    // --- 4. Projects & Trash ---
    add_path(
        &mut paths,
        "/api/project/create",
        "post",
        op(
            "Projects & Trash",
            "createProject",
            "Tạo thư mục project mới trong workspace",
            "Tạo project mới theo template.",
            vec![],
            Some(json_body(
                schema_ref("CreateProjectRequest"),
                json!({ "name": "my-new-app", "template": "standard", "description": "Mô tả project" }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/project/pin",
        "get",
        op(
            "Projects & Trash",
            "getProjectPin",
            "Trạng thái ghim của project",
            "Kiểm tra một project có đang được ghim lên đầu danh sách hay không.",
            vec![q_param("name", "string", true, "Tên project")],
            None,
            json_ok_schema(json!({
                "type": "object",
                "properties": {
                    "name": { "type": "string" },
                    "pinned": { "type": "boolean" }
                }
            })),
        ),
    );
    add_path(
        &mut paths,
        "/api/project/pin",
        "post",
        op(
            "Projects & Trash",
            "setProjectPin",
            "Ghim hoặc bỏ ghim project",
            "Lưu trạng thái ghim project vào SQLite và đồng bộ danh sách xuống mọi client.",
            vec![],
            Some(json_body(
                json!({
                    "type": "object",
                    "required": ["name", "pinned"],
                    "properties": {
                        "name": { "type": "string" },
                        "pinned": { "type": "boolean" }
                    }
                }),
                json!({ "name": "muop-agent", "pinned": true }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/project/delete",
        "post",
        op(
            "Projects & Trash",
            "deleteProject",
            "Ẩn project (đưa vào Thùng rác)",
            "Ẩn project và các conversation thuộc project đó.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["name"], "properties": { "name": { "type": "string" } } }),
                json!({ "name": "my-project" }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/conversation/delete",
        "post",
        op(
            "Projects & Trash",
            "deleteConversation",
            "Ẩn conversation (đưa vào Thùng rác)",
            "Ẩn conversation khỏi danh sách chính.",
            vec![],
            Some(json_body(
                schema_ref("ConversationIdRequest"),
                json!({ "conversationId": "conv-123" }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/conversation/clean",
        "post",
        op(
            "Projects & Trash",
            "cleanOldConversations",
            "Dọn conversation cũ không ghim vào Thùng rác",
            "Chuyển các conversation quá số ngày không tương tác (mặc định 30 ngày), không ghim và không đang chạy vào Thùng rác. Dùng dryRun=true để chỉ đếm trước.",
            vec![],
            Some(json_body(
                json!({
                    "type": "object",
                    "properties": {
                        "olderThanDays": { "type": "integer", "default": 30 },
                        "dryRun": { "type": "boolean", "default": false }
                    }
                }),
                json!({ "olderThanDays": 30, "dryRun": false }),
            )),
            json_ok_schema(json!({
                "type": "object",
                "properties": {
                    "ok": { "type": "boolean" },
                    "cleanedCount": { "type": "integer" },
                    "cleanedIds": { "type": "array", "items": { "type": "string" } },
                    "olderThanDays": { "type": "integer" },
                    "dryRun": { "type": "boolean" },
                    "message": { "type": "string" }
                }
            })),
        ),
    );
    add_path(
        &mut paths,
        "/api/project/agents",
        "get",
        op(
            "Projects & Trash",
            "getProjectAgents",
            "Danh sách agents, skills và rules của project",
            "Đọc từ .agents và cấu hình project.",
            vec![
                q_param("path", "string", false, "Đường dẫn project"),
                q_param("name", "string", false, "Tên project (alias)"),
            ],
            None,
            json_ok_schema(schema_ref("ProjectAgentsResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/claude/extensions",
        "get",
        op(
            "Projects & Trash",
            "getClaudeExtensions",
            "Danh sách skill/agent/command Claude Code",
            "Quét extension Claude Code trong project và user scope của tài khoản Main hoặc sandbox (`accountId`).",
            vec![
                q_param("path", "string", false, "Đường dẫn project"),
                q_param(
                    "accountId",
                    "string",
                    false,
                    "Id tài khoản Claude sandbox (`sb-...`); bỏ trống hoặc `main` = tài khoản chính",
                ),
            ],
            None,
            json_ok_schema(
                json!({ "type": "object", "properties": { "ok": { "type": "boolean" }, "items": { "type": "array", "items": { "type": "object" } } } }),
            ),
        ),
    );
    add_path(
        &mut paths,
        "/api/mcp/tools",
        "get",
        op(
            "Projects & Trash",
            "listMcpTools",
            "Danh mục MCP tools của máy chủ",
            "Phục vụ menu `/` trên thanh chat.",
            vec![],
            None,
            json_ok_schema(
                json!({ "type": "object", "properties": { "items": { "type": "array", "items": { "type": "object" } } } }),
            ),
        ),
    );
    add_path(
        &mut paths,
        "/api/trash",
        "get",
        op(
            "Projects & Trash",
            "listTrash",
            "Danh sách conversation và project trong Thùng rác",
            "Trả về conversations và projects đã ẩn kèm thời điểm ẩn.",
            vec![],
            None,
            json_ok_schema(schema_ref("TrashListResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/trash/restore",
        "post",
        op(
            "Projects & Trash",
            "restoreTrashItem",
            "Khôi phục item từ Thùng rác",
            "kind: conversation hoặc project.",
            vec![],
            Some(json_body(
                schema_ref("TrashActionRequest"),
                json!({ "kind": "conversation", "id": "conv-123" }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/trash/purge",
        "post",
        op(
            "Projects & Trash",
            "purgeTrashItem",
            "Xóa vĩnh viễn item khỏi máy chủ",
            "Xóa file thật trên đĩa (không thể hoàn tác).",
            vec![],
            Some(json_body(
                schema_ref("TrashActionRequest"),
                json!({ "kind": "conversation", "id": "conv-123" }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );

    add_path(
        &mut paths,
        "/api/trash/purge-all",
        "post",
        op(
            "Projects & Trash",
            "purgeAllTrash",
            "Xóa vĩnh viễn mọi item trong Thùng rác",
            "Xóa file thật trên đĩa cho mọi project và conversation đã ẩn (không thể hoàn tác). Project xóa trước, kéo theo conversation của project. Nếu còn mục lỗi (đang chạy, nằm ngoài thư mục project...) thì trả 409 kèm lý do đầu tiên; các mục khác vẫn được xóa.",
            vec![],
            None,
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );

    // --- 5. Git ---
    add_path(
        &mut paths,
        "/api/git/history",
        "get",
        op(
            "Git",
            "getGitHistory",
            "Lịch sử commit Git của project",
            "Trả về nhánh hiện tại, danh sách nhánh và danh sách commit.",
            vec![
                q_param(
                    "projectPath",
                    "string",
                    true,
                    "Đường dẫn tuyệt đối tới project",
                ),
                q_param("branch", "string", false, "Tên nhánh"),
                q_param(
                    "limit",
                    "integer",
                    false,
                    "Số commit tối đa (mặc định 100, max 500)",
                ),
            ],
            None,
            json_ok_schema(schema_ref("GitHistoryResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/git/status",
        "get",
        op(
            "Git",
            "getGitStatus",
            "Trạng thái file thay đổi so với HEAD",
            "Trả về map đường dẫn -> created | modified | deleted.",
            vec![q_param("projectPath", "string", true, "Đường dẫn project")],
            None,
            json_ok_schema(schema_ref("GitStatusResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/git/commit",
        "get",
        op(
            "Git",
            "getGitCommit",
            "Chi tiết và danh sách file đổi của một commit",
            "hash phải là chuỗi hex 4-40 ký tự.",
            vec![
                q_param("projectPath", "string", true, "Đường dẫn project"),
                q_param("hash", "string", true, "Commit hash"),
            ],
            None,
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/git/commit",
        "post",
        op(
            "Git",
            "createGitCommit",
            "Stage toàn bộ thay đổi và tạo Git commit mới",
            "Chạy git add -A (khi stageAll=true) và git commit -m <message>.",
            vec![],
            Some(json_body(
                json!({
                    "type": "object",
                    "required": ["projectPath", "message"],
                    "properties": {
                        "projectPath": { "type": "string" },
                        "message": { "type": "string" },
                        "stageAll": { "type": "boolean" }
                    }
                }),
                json!({ "projectPath": "/path/to/project", "message": "feat: update UI", "stageAll": true }),
            )),
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/git/push",
        "post",
        op(
            "Git",
            "gitPush",
            "Đẩy commit lên remote (git push)",
            "Thực hiện git push cho nhánh đã chọn.",
            vec![],
            Some(json_body(
                json!({
                    "type": "object",
                    "required": ["projectPath", "branch"],
                    "properties": { "projectPath": { "type": "string" }, "branch": { "type": "string" } }
                }),
                json!({ "projectPath": "/path/to/project", "branch": "main" }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );

    // --- 6. Plans & Interactions ---
    add_pm_delegation_paths(&mut paths);
    add_path(
        &mut paths,
        "/api/plan/pending",
        "get",
        op(
            "Plans & Interactions",
            "getPendingPlans",
            "Danh sách Plan artifact đang chờ duyệt",
            "Tìm các file kế hoạch trong brain có RequestFeedback: true.",
            vec![q_param("id", "string", true, "ID conversation")],
            None,
            json_ok_schema(
                json!({ "type": "object", "properties": { "ok": { "type": "boolean" }, "plans": { "type": "array", "items": { "type": "object" } } } }),
            ),
        ),
    );
    add_path(
        &mut paths,
        "/api/plan/action",
        "post",
        op(
            "Plans & Interactions",
            "performPlanAction",
            "Duyệt, từ chối hoặc hủy kế hoạch",
            "action: approve | reject | cancel.",
            vec![],
            Some(json_body(
                schema_ref("PlanActionRequest"),
                json!({
                    "conversationId": "conv-123",
                    "fileName": "implementation_plan.md",
                    "action": "approve",
                    "feedback": "",
                    "model": "agy:default"
                }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/claude/pending",
        "get",
        op(
            "Plans & Interactions",
            "getClaudePending",
            "Lấy tương tác AskUserQuestion / ExitPlanMode đang chờ",
            "Trả về pending = null nếu không có gì chờ.",
            vec![q_param("id", "string", true, "ID conversation")],
            None,
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/claude/respond",
        "post",
        op(
            "Plans & Interactions",
            "respondClaudePending",
            "Trả lời câu hỏi hoặc duyệt kế hoạch của Claude Code",
            "Gửi answers hoặc decision (approve | cancel | feedback).",
            vec![],
            Some(json_body(
                schema_ref("ClaudeInteractionResponse"),
                json!({
                    "conversationId": "conv-123",
                    "toolUseId": "toolu_01ABC",
                    "projectPath": "/path/to/project",
                    "model": "claude-cli:claude-sonnet-4-5",
                    "decision": "approve",
                    "feedback": "",
                    "answers": []
                }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/ai-questions",
        "get",
        op(
            "Plans & Interactions",
            "getAiQuestions",
            "Danh sách câu hỏi AI (agy) của conversation",
            "Trả về mảng AIQuestion.",
            vec![q_param("conversationId", "string", true, "ID conversation")],
            None,
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/ai-questions/answer",
        "post",
        op(
            "Plans & Interactions",
            "answerAiQuestion",
            "Ghi câu trả lời cho câu hỏi AI (agy)",
            "Cập nhật trạng thái đã trả lời và phát socket ai-question:answered.",
            vec![],
            Some(json_body(
                json!({
                    "type": "object",
                    "required": ["questionId", "answer"],
                    "properties": { "questionId": { "type": "string" }, "answer": { "type": "string" } }
                }),
                json!({ "questionId": "q-1", "answer": "Đồng ý" }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );

    // --- 7. Files & FS Ops ---
    add_path(
        &mut paths,
        "/api/files/list",
        "get",
        op(
            "Files & FS Ops",
            "filesList",
            "Liệt kê thư mục trên server (legacy)",
            "Trả danh sách ServerFileEntry.",
            vec![
                q_param("path", "string", false, "Đường dẫn thư mục"),
                q_param("showHidden", "boolean", false, "Hiện tệp ẩn"),
            ],
            None,
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/files/read",
        "get",
        op(
            "Files & FS Ops",
            "filesRead",
            "Đọc tệp văn bản kèm gitDiff",
            "Trả nội dung đầy đủ đến 5 MiB. truncated báo nội dung xem trước đã bị cắt. mtimeMs là thời điểm sửa tính theo mili giây Unix, bằng 0 nếu không đọc được.",
            vec![q_param("path", "string", true, "Đường dẫn tệp")],
            None,
            json_ok_schema(json!({
                "type": "object",
                "properties": {
                    "ok": { "type": "boolean" },
                    "path": { "type": "string" },
                    "name": { "type": "string" },
                    "size": { "type": "integer", "format": "int64" },
                    "mtimeMs": { "type": "integer", "format": "int64" },
                    "truncated": { "type": "boolean" },
                    "isBinary": { "type": "boolean" },
                    "isImage": { "type": "boolean" },
                    "content": { "type": "string" },
                    "gitDiff": { "type": "string" },
                    "error": { "type": "string" }
                }
            })),
        ),
    );
    add_path(
        &mut paths,
        "/api/files/write",
        "post",
        op(
            "Files & FS Ops",
            "filesWrite",
            "Ghi nội dung UTF-8 vào tệp",
            "Ghi nguyên tử và giữ quyền của tệp cũ. Đường dẫn tuyệt đối. Nội dung trên 5 MiB trả too_large. Với createOnly=true, bỏ qua create và expectedMtimeMs, chỉ tạo mới. Nếu đích đã tồn tại hoặc xuất hiện trong lúc ghi, trả ok=false và errorCode=exists, giữ nguyên đích. Khi createOnly=false, tệp chưa tồn tại và create=false trả not_found, expectedMtimeMs khác mtime trên đĩa trả conflict và mtimeMs hiện tại.",
            vec![],
            Some(json_body(
                json!({
                    "type": "object",
                    "required": ["path", "content"],
                    "properties": {
                        "path": { "type": "string" },
                        "content": { "type": "string" },
                        "expectedMtimeMs": { "type": "integer", "format": "int64" },
                        "create": { "type": "boolean", "default": false },
                        "createOnly": { "type": "boolean", "default": false }
                    }
                }),
                json!({ "path": "/tmp/work/note.txt", "content": "Ghi chú\n", "create": true }),
            )),
            file_operation_response(json!({
                "path": { "type": "string" },
                "size": { "type": "integer", "format": "int64" },
                "mtimeMs": { "type": "integer", "format": "int64" },
                "conflict": { "type": "boolean" }
            })),
        ),
    );
    add_path(
        &mut paths,
        "/api/files/create",
        "post",
        op(
            "Files & FS Ops",
            "filesCreate",
            "Tạo tệp rỗng hoặc thư mục",
            "Nhận đường dẫn tuyệt đối và tạo các thư mục cha còn thiếu. Trả exists nếu đích đã tồn tại.",
            vec![],
            Some(json_body(
                json!({
                    "type": "object",
                    "required": ["path", "kind"],
                    "properties": {
                        "path": { "type": "string" },
                        "kind": { "type": "string", "enum": ["file", "dir"] }
                    }
                }),
                json!({ "path": "/tmp/work/src", "kind": "dir" }),
            )),
            file_operation_response(json!({ "path": { "type": "string" } })),
        ),
    );
    add_path(
        &mut paths,
        "/api/files/rename",
        "post",
        op(
            "Files & FS Ops",
            "filesRename",
            "Đổi tên tệp hoặc thư mục",
            "Nhận hai đường dẫn tuyệt đối và tạo các thư mục cha còn thiếu của đích. Trả exists nếu đích đã tồn tại hoặc not_found nếu thiếu nguồn.",
            vec![],
            Some(json_body(
                json!({
                    "type": "object",
                    "required": ["from", "to"],
                    "properties": {
                        "from": { "type": "string" },
                        "to": { "type": "string" }
                    }
                }),
                json!({ "from": "/tmp/work/note.txt", "to": "/tmp/work/notes/today.txt" }),
            )),
            file_operation_response(json!({
                "from": { "type": "string" },
                "to": { "type": "string" }
            })),
        ),
    );
    add_path(
        &mut paths,
        "/api/files/delete",
        "post",
        op(
            "Files & FS Ops",
            "filesDelete",
            "Chuyển tệp hoặc thư mục vào thùng rác",
            "Nhận đường dẫn tuyệt đối. permanent=true xóa vĩnh viễn. Khi thùng rác không dùng được, trả trash_unavailable. Đường dẫn được bảo vệ trả protected.",
            vec![],
            Some(json_body(
                json!({
                    "type": "object",
                    "required": ["path"],
                    "properties": {
                        "path": { "type": "string" },
                        "permanent": { "type": "boolean", "default": false }
                    }
                }),
                json!({ "path": "/tmp/work/note.txt" }),
            )),
            file_operation_response(json!({
                "path": { "type": "string" },
                "trashed": { "type": "boolean" }
            })),
        ),
    );
    add_path(
        &mut paths,
        "/api/files/lines",
        "get",
        op(
            "Files & FS Ops",
            "filesReadLines",
            "Đọc tệp lớn theo từng đoạn dòng (có index)",
            "limit mặc định 200, tối đa 400 dòng/lần.",
            vec![
                q_param("path", "string", true, "Đường dẫn tệp"),
                q_param("offset", "integer", false, "Dòng bắt đầu (từ 0)"),
                q_param(
                    "limit",
                    "integer",
                    false,
                    "Số dòng (mặc định 200, tối đa 400)",
                ),
            ],
            None,
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/files/download",
        "get",
        op(
            "Files & FS Ops",
            "filesDownload",
            "Tải xuống tệp (nhị phân / xem ảnh)",
            "Trả nội dung tệp kèm Content-Type.",
            vec![q_param("path", "string", true, "Đường dẫn tệp")],
            None,
            binary_ok("application/octet-stream"),
        ),
    );

    // --- 8. LSP & Code ---
    add_path(
        &mut paths,
        "/api/lsp/settings",
        "get",
        op(
            "LSP & Code",
            "getLspSettings",
            "Lấy trạng thái Language Server (Go, Dart, Rust)",
            "Trả về đường dẫn phát hiện/cấu hình của gopls, dart, rust-analyzer.",
            vec![],
            None,
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/lsp/settings",
        "post",
        op(
            "LSP & Code",
            "setLspSettings",
            "Cấu hình đường dẫn Language Server",
            "language: go | dart | rust.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["language", "path"], "properties": { "language": { "type": "string" }, "path": { "type": "string" } } }),
                json!({ "language": "rust", "path": "/usr/bin/rust-analyzer" }),
            )),
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/code/fold",
        "get",
        op(
            "LSP & Code",
            "getCodeFold",
            "Lấy vùng gấp code (folding ranges) từ LSP",
            "Hỗ trợ tệp Go, Dart, Rust.",
            vec![q_param("path", "string", true, "Đường dẫn tệp")],
            None,
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/code/symbols",
        "get",
        op(
            "LSP & Code",
            "getCodeSymbols",
            "Lấy danh sách ký hiệu/hàm trong tệp",
            "Dòng đếm từ 0.",
            vec![q_param("path", "string", true, "Đường dẫn tệp")],
            None,
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/code/tokens",
        "get",
        op(
            "LSP & Code",
            "getCodeTokens",
            "Lấy semantic tokens tô màu cú pháp",
            "Trả kinds và mảng data bộ 4 số.",
            vec![q_param("path", "string", true, "Đường dẫn tệp")],
            None,
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/code/definition",
        "post",
        op(
            "LSP & Code",
            "gotoCodeDefinition",
            "Nhảy tới định nghĩa (Go to Definition)",
            "Tọa độ line, character đếm từ 0.",
            vec![],
            Some(json_body(
                schema_ref("CodePositionRequest"),
                json!({ "path": "/path/to/main.rs", "line": 10, "character": 5 }),
            )),
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/code/references",
        "post",
        op(
            "LSP & Code",
            "findCodeReferences",
            "Tìm tất cả nơi tham chiếu (References)",
            "Tọa độ line, character đếm từ 0.",
            vec![],
            Some(json_body(
                schema_ref("CodePositionRequest"),
                json!({ "path": "/path/to/main.rs", "line": 10, "character": 5 }),
            )),
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/code/hover",
        "post",
        op(
            "LSP & Code",
            "getCodeHover",
            "Xem thông tin kiểu/tài liệu khi trỏ chuột (Hover)",
            "Trả về contents Markdown từ LSP.",
            vec![],
            Some(json_body(
                schema_ref("CodePositionRequest"),
                json!({ "path": "/path/to/main.rs", "line": 10, "character": 5 }),
            )),
            json_ok_schema(json!({ "type": "object" })),
        ),
    );

    // --- 9. SSH, SFTP & Processes ---
    add_path(
        &mut paths,
        "/api/ssh/hosts",
        "get",
        op(
            "SSH, SFTP & Processes",
            "listSshHosts",
            "Danh sách máy SSH đã lưu (gồm Máy này)",
            "Trả về mảng SshHostDto.",
            vec![],
            None,
            json_ok_schema(json!({ "type": "array", "items": schema_ref("SshHostDto") })),
        ),
    );
    add_path(
        &mut paths,
        "/api/ssh/sessions",
        "get",
        op(
            "SSH, SFTP & Processes",
            "listSshSessions",
            "Danh sách phiên terminal SSH đang mở",
            "Trả về mảng SshSessionInfo.",
            vec![],
            None,
            json_ok_schema(json!({ "type": "array", "items": { "type": "object" } })),
        ),
    );
    add_path(
        &mut paths,
        "/api/ssh/hosts/save",
        "post",
        op(
            "SSH, SFTP & Processes",
            "saveSshHost",
            "Thêm hoặc sửa thông tin máy SSH",
            "authType: password | key | local.",
            vec![],
            Some(json_body(
                schema_ref("SshHostSaveRequest"),
                json!({ "id": 0, "name": "Prod Server", "host": "192.168.1.50", "port": 22, "username": "ubuntu", "authType": "key", "password": "", "privateKey": "" }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/ssh/hosts/delete",
        "post",
        op(
            "SSH, SFTP & Processes",
            "deleteSshHost",
            "Xóa máy SSH theo id",
            "Không thể xóa Máy này (builtin).",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["id"], "properties": { "id": { "type": "integer" } } }),
                json!({ "id": 2 }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/ssh/exec",
        "post",
        op(
            "SSH, SFTP & Processes",
            "execSshCommand",
            "Chạy lệnh shell một lần trên máy SSH hoặc Máy này",
            "Hỗ trợ password/sudo password và timeoutSecs.",
            vec![],
            Some(json_body(
                schema_ref("SshExecRequest"),
                json!({ "hostId": 1, "command": "uname -a", "timeoutSecs": 30 }),
            )),
            json_ok_schema(schema_ref("SshExecResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/processes",
        "get",
        op(
            "SSH, SFTP & Processes",
            "getProcessesSnapshot",
            "Snapshot tiến trình CPU/RAM của một máy",
            "hostId mặc định 0/1 cho Máy này hoặc id máy SSH.",
            vec![q_param("hostId", "integer", false, "ID máy SSH")],
            None,
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/processes/kill",
        "post",
        op(
            "SSH, SFTP & Processes",
            "killProcess",
            "Dừng tiến trình (TERM/KILL) trên máy đã chọn",
            "Gửi tín hiệu dừng tới PID.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["hostId", "pid"], "properties": { "hostId": { "type": "integer" }, "pid": { "type": "integer" }, "force": { "type": "boolean" } } }),
                json!({ "hostId": 1, "pid": 12345, "force": false }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/sftp/open",
        "post",
        op(
            "SSH, SFTP & Processes",
            "sftpOpen",
            "Mở phiên SFTP tới máy SSH",
            "Tạo hoặc gắn lại ControlMaster cho hostId.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["hostId"], "properties": { "hostId": { "type": "integer" } } }),
                json!({ "hostId": 2 }),
            )),
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/sftp/local",
        "post",
        op(
            "SSH, SFTP & Processes",
            "sftpOpenLocal",
            "Mở phiên duyệt tệp trực tiếp trên Máy này",
            "Không cần sshd.",
            vec![],
            None,
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/sftp/close",
        "post",
        op(
            "SSH, SFTP & Processes",
            "sftpClose",
            "Đóng phiên SFTP",
            "Đóng ControlMaster và xóa socket tạm.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["sessionId"], "properties": { "sessionId": { "type": "string" } } }),
                json!({ "sessionId": "sftp-1" }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/sftp/list",
        "post",
        op(
            "SSH, SFTP & Processes",
            "sftpList",
            "Liệt kê thư mục trong phiên SFTP",
            "Trả danh sách tệp/thư mục.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["sessionId", "path"], "properties": { "sessionId": { "type": "string" }, "path": { "type": "string" } } }),
                json!({ "sessionId": "sftp-1", "path": "/home/user" }),
            )),
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/sftp/op",
        "post",
        op(
            "SSH, SFTP & Processes",
            "sftpOp",
            "Thao tác mkdir / delete / rename qua SFTP",
            "op: mkdir | delete | rename.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["sessionId", "op"], "properties": { "sessionId": { "type": "string" }, "op": { "type": "string" }, "path": { "type": "string" }, "targetPath": { "type": "string" } } }),
                json!({ "sessionId": "sftp-1", "op": "mkdir", "path": "/home/user/newdir" }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/sftp/upload",
        "post",
        op(
            "SSH, SFTP & Processes",
            "sftpUpload",
            "Tải tệp lên máy qua SFTP",
            "Gửi dữ liệu base64 lên remotePath.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["sessionId", "path", "dataBase64"], "properties": { "sessionId": { "type": "string" }, "path": { "type": "string" }, "dataBase64": { "type": "string" } } }),
                json!({ "sessionId": "sftp-1", "path": "/tmp/a.txt", "dataBase64": "aGVsbG8=" }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/sftp/read",
        "post",
        op(
            "SSH, SFTP & Processes",
            "sftpRead",
            "Đọc nhanh nội dung tệp văn bản qua SFTP",
            "Trả về nội dung text để xem trước.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["sessionId", "path"], "properties": { "sessionId": { "type": "string" }, "path": { "type": "string" } } }),
                json!({ "sessionId": "sftp-1", "path": "/tmp/a.txt" }),
            )),
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/sftp/download/prepare",
        "post",
        op(
            "SSH, SFTP & Processes",
            "sftpPrepareDownload",
            "Chuẩn bị tải xuống qua SFTP và trả về download id",
            "Dùng id gọi GET /api/sftp/download/{id}.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["sessionId", "path"], "properties": { "sessionId": { "type": "string" }, "path": { "type": "string" } } }),
                json!({ "sessionId": "sftp-1", "path": "/tmp/a.bin" }),
            )),
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/sftp/download/{id}",
        "get",
        op(
            "SSH, SFTP & Processes",
            "sftpDownloadGet",
            "Tải luồng tệp đã chuẩn bị theo id",
            "Trả về nhị phân kèm Content-Length.",
            vec![p_param(
                "id",
                "string",
                "ID tải xuống từ /api/sftp/download/prepare",
            )],
            None,
            binary_ok("application/octet-stream"),
        ),
    );

    // --- 10. Docker & Screen ---
    add_path(
        &mut paths,
        "/api/docker/sessions",
        "get",
        op(
            "Docker & Screen",
            "listDockerSessions",
            "Danh sách phiên Docker đang mở",
            "Trả mảng DockerSessionDto.",
            vec![],
            None,
            json_ok_schema(json!({ "type": "array", "items": schema_ref("DockerSessionDto") })),
        ),
    );
    add_path(
        &mut paths,
        "/api/docker/sessions/open",
        "post",
        op(
            "Docker & Screen",
            "openDockerSession",
            "Mở phiên Docker cho một máy SSH",
            "Tạo hoặc tái sử dụng phiên hiện có.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["hostId"], "properties": { "hostId": { "type": "integer" } } }),
                json!({ "hostId": 1 }),
            )),
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/docker/sessions/scan",
        "post",
        op(
            "Docker & Screen",
            "scanDockerSession",
            "Quét lại danh sách container đang chạy",
            "Cập nhật containers trong session.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["sessionId"], "properties": { "sessionId": { "type": "string" } } }),
                json!({ "sessionId": "docker-1" }),
            )),
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/docker/sessions/action",
        "post",
        op(
            "Docker & Screen",
            "actionDockerContainers",
            "Thực hiện stop hoặc restart trên container",
            "containerIds phải là hex 12-64 ký tự.",
            vec![],
            Some(json_body(
                json!({
                    "type": "object",
                    "required": ["sessionId", "action", "containerIds"],
                    "properties": {
                        "sessionId": { "type": "string" },
                        "action": { "type": "string", "enum": ["stop", "restart"] },
                        "containerIds": { "type": "array", "items": { "type": "string" } }
                    }
                }),
                json!({ "sessionId": "docker-1", "action": "restart", "containerIds": ["a1b2c3d4e5f6"] }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/docker/sessions/close",
        "post",
        op(
            "Docker & Screen",
            "closeDockerSession",
            "Đóng phiên Docker",
            "Dọn ControlMaster và thư mục tạm.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["sessionId"], "properties": { "sessionId": { "type": "string" } } }),
                json!({ "sessionId": "docker-1" }),
            )),
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/screen/status",
        "get",
        op(
            "Docker & Screen",
            "getScreenStatus",
            "Trạng thái chia sẻ/quay màn hình server",
            "Trả streaming, starting, height, fps, viewerUrl.",
            vec![],
            None,
            json_ok_schema(schema_ref("ScreenStatus")),
        ),
    );
    add_path(
        &mut paths,
        "/api/screen/windows",
        "get",
        op(
            "Docker & Screen",
            "getScreenWindows",
            "Cửa sổ app có thể quay riêng",
            "Trả {ok, windows[{id,title,app,pid,x,y,w,h,focused,minimized}], activeWindow}. Linux cần tiện ích GNOME muop-windows@muop.vn (thiếu thì ok=false, needsExtension=true); macOS cần quyền Ghi màn hình. Chọn bằng POST /api/screen/select {windowId} hoặc POST /api/screen/start {windowId}.",
            vec![],
            None,
            json_ok_schema(schema_ref("ScreenStatus")),
        ),
    );
    add_path(
        &mut paths,
        "/api/screen/displays",
        "get",
        op(
            "Docker & Screen",
            "getScreenDisplays",
            "Màn hình macOS được cấp để quay",
            "Chỉ macOS. Trả {ok, displays[{index,name,width,height,granted,active}]}. Đây là danh sách chọn ở menu bar của máy chủ; app Flutter chỉ chuyển giữa các màn đã cấp. Linux trả ok=false.",
            vec![],
            None,
            json_ok_schema(json!({"type": "object"})),
        ),
    );
    add_path(
        &mut paths,
        "/api/screen/displays",
        "post",
        op(
            "Docker & Screen",
            "setScreenDisplays",
            "Đặt danh sách màn hình macOS được cấp",
            "Chỉ macOS. Body {granted:[index...]}, tối thiểu một màn. Nếu màn đang quay không còn được cấp thì chuyển sang màn được cấp đầu tiên. Trả {ok, status} hoặc {ok:false, error, status}.",
            vec![],
            Some(json_body(
                json!({"type": "object", "properties": {"granted": {"type": "array", "items": {"type": "integer"}}}}),
                json!({"granted": [0, 1]}),
            )),
            json_ok_schema(schema_ref("ScreenStatus")),
        ),
    );
    add_path(
        &mut paths,
        "/api/screen/toggle",
        "post",
        op(
            "Docker & Screen",
            "toggleScreenStream",
            "Bật hoặc tắt chia sẻ màn hình server",
            "Đảo trạng thái stream màn hình.",
            vec![],
            None,
            json_ok_schema(schema_ref("ScreenStatus")),
        ),
    );
    add_path(
        &mut paths,
        "/api/screen/enable-control",
        "post",
        op(
            "Docker & Screen",
            "enableScreenControl",
            "Bật chế độ điều khiển chuột/phím từ xa",
            "Cấp quyền điều khiển remote control.",
            vec![],
            None,
            json_ok_schema(schema_ref("ScreenStatus")),
        ),
    );
    add_path(
        &mut paths,
        "/api/screen/frame",
        "get",
        op(
            "Docker & Screen",
            "getScreenFrame",
            "Long-poll lấy khung hình JPEG mới nhất",
            "Trả 200 image/jpeg kèm X-Frame-Seq hoặc 204 khi không đổi.",
            vec![
                q_param("after", "integer", false, "Số thứ tự frame trước đó"),
                q_param(
                    "wait",
                    "integer",
                    false,
                    "Thời gian chờ ms (mặc định 2500, tối đa 10000)",
                ),
            ],
            None,
            binary_ok("image/jpeg"),
        ),
    );
    add_path(
        &mut paths,
        "/api/screen/stream",
        "get",
        op(
            "Docker & Screen",
            "getScreenMjpegStream",
            "Luồng MJPEG liên tục (multipart/x-mixed-replace)",
            "Phát trực tiếp trong trình duyệt hoặc viewer.",
            vec![],
            None,
            binary_ok("multipart/x-mixed-replace"),
        ),
    );
    add_path(
        &mut paths,
        "/api/screen/tiles",
        "get",
        op(
            "Docker & Screen",
            "getScreenTiles",
            "Lấy danh sách tile vùng thay đổi màn hình",
            "Phục vụ render màn hình hiệu năng cao.",
            vec![],
            None,
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/server/restart",
        "post",
        op(
            "Docker & Screen",
            "restartServer",
            "Khởi động lại muop-agent-server",
            "Kích hoạt restart dịch vụ máy chủ.",
            vec![],
            None,
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/server/shutdown",
        "post",
        op(
            "Docker & Screen",
            "shutdownServer",
            "Tắt muop-agent-server",
            "Dừng tiến trình máy chủ.",
            vec![],
            None,
            json_ok_schema(schema_ref("OkResponse")),
        ),
    );

    // --- 11. Auth & Setup ---
    add_path(
        &mut paths,
        "/api/agy/auth/status",
        "get",
        op(
            "Auth & Setup",
            "getAgyAuthStatus",
            "Trạng thái đăng nhập Antigravity (agy)",
            "Trả AgyAuthEvent.",
            vec![],
            None,
            json_ok_schema(schema_ref("AgyAuthEvent")),
        ),
    );
    add_path(
        &mut paths,
        "/api/agy/auth/check",
        "post",
        op(
            "Auth & Setup",
            "checkAgyAuth",
            "Kiểm tra lại phiên đăng nhập agy",
            "Xác nhận đăng nhập từ terminal hoặc keychain.",
            vec![],
            None,
            json_ok_schema(schema_ref("AgyAuthEvent")),
        ),
    );
    add_path(
        &mut paths,
        "/api/agy/auth/logout",
        "post",
        op(
            "Auth & Setup",
            "logoutAgy",
            "Đăng xuất tài khoản agy",
            "Gọi RPC AuthLogout của hub.",
            vec![],
            None,
            json_ok_schema(schema_ref("AgyAuthEvent")),
        ),
    );
    add_path(
        &mut paths,
        "/api/agy/auth/login/start",
        "post",
        op(
            "Auth & Setup",
            "startAgyLogin",
            "Bắt đầu luồng đăng nhập agy",
            "Mở phiên đăng nhập và trả loginUrl.",
            vec![],
            None,
            json_ok_schema(schema_ref("AgyAuthEvent")),
        ),
    );
    add_path(
        &mut paths,
        "/api/agy/auth/login/submit",
        "post",
        op(
            "Auth & Setup",
            "submitAgyLoginCode",
            "Gửi mã xác thực Google cho agy",
            "Nhập mã OAuth từ trình duyệt.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["code"], "properties": { "code": { "type": "string" } } }),
                json!({ "code": "4/0A..." }),
            )),
            json_ok_schema(schema_ref("AgyAuthEvent")),
        ),
    );
    add_path(
        &mut paths,
        "/api/agy/auth/login/cancel",
        "post",
        op(
            "Auth & Setup",
            "cancelAgyLogin",
            "Hủy luồng đăng nhập agy",
            "Đóng terminal đăng nhập.",
            vec![],
            None,
            json_ok_schema(schema_ref("AgyAuthEvent")),
        ),
    );
    add_path(
        &mut paths,
        "/api/agy/verification/recheck",
        "post",
        op(
            "Auth & Setup",
            "recheckAgyVerification",
            "Kiểm tra lại trạng thái xác minh tài khoản agy",
            "Dùng sau khi người dùng mở link xác minh trên trình duyệt.",
            vec![],
            None,
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/claude/auth/status",
        "get",
        op(
            "Auth & Setup",
            "getClaudeAuthStatus",
            "Trạng thái đăng nhập Claude Code",
            "Trả ClaudeAuthResponse.",
            vec![],
            None,
            json_ok_schema(schema_ref("ClaudeAuthResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/claude/auth/logout",
        "post",
        op(
            "Auth & Setup",
            "logoutClaude",
            "Đăng xuất Claude Code",
            "Xóa phiên đăng nhập Claude CLI.",
            vec![],
            None,
            json_ok_schema(schema_ref("ClaudeAuthResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/claude/auth/login/start",
        "post",
        op(
            "Auth & Setup",
            "startClaudeLogin",
            "Bắt đầu đăng nhập Claude Code",
            "Alias: /api/claude/auth/start.",
            vec![],
            None,
            json_ok_schema(schema_ref("ClaudeAuthResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/claude/auth/login/submit",
        "post",
        op(
            "Auth & Setup",
            "submitClaudeLoginCode",
            "Gửi mã xác thực Anthropic cho Claude Code",
            "Alias: /api/claude/auth/submit.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["code"], "properties": { "code": { "type": "string" } } }),
                json!({ "code": "code#state" }),
            )),
            json_ok_schema(schema_ref("ClaudeAuthResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/claude/auth/login/cancel",
        "post",
        op(
            "Auth & Setup",
            "cancelClaudeLogin",
            "Hủy luồng đăng nhập Claude Code",
            "Alias: /api/claude/auth/cancel.",
            vec![],
            None,
            json_ok_schema(schema_ref("ClaudeAuthResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/codex/auth/status",
        "get",
        op(
            "Auth & Setup",
            "getCodexAuthStatus",
            "Trạng thái đăng nhập Codex",
            "Đọc `account/read` của codex app-server (email, gói). Trả CodexAuthEvent; lỗi nằm trong phase/error.",
            vec![],
            None,
            json_ok_schema(schema_ref("CodexAuthEvent")),
        ),
    );
    add_path(
        &mut paths,
        "/api/codex/auth/login/start",
        "post",
        op(
            "Auth & Setup",
            "startCodexLogin",
            "Bắt đầu đăng nhập ChatGPT cho Codex",
            "Gọi `account/login/start` (type chatgpt). Trả loginUrl để mở trong trình duyệt; hoàn tất qua notification `account/login/completed`. Alias: /api/codex/auth/start.",
            vec![],
            None,
            json_ok_schema(schema_ref("CodexAuthEvent")),
        ),
    );
    add_path(
        &mut paths,
        "/api/codex/auth/login/cancel",
        "post",
        op(
            "Auth & Setup",
            "cancelCodexLogin",
            "Hủy lần đăng nhập Codex đang chờ",
            "Gọi `account/login/cancel` với loginId đang chờ. Alias: /api/codex/auth/cancel.",
            vec![],
            None,
            json_ok_schema(schema_ref("CodexAuthEvent")),
        ),
    );
    add_path(
        &mut paths,
        "/api/codex/auth/logout",
        "post",
        op(
            "Auth & Setup",
            "logoutCodex",
            "Đăng xuất Codex",
            "Gọi `account/logout`, xóa danh sách model codex đã lưu và quota Codex, rồi đẩy quotas:update.",
            vec![],
            None,
            json_ok_schema(schema_ref("CodexAuthEvent")),
        ),
    );
    for (provider_slug, tag_label, op_prefix) in [
        ("claude", "Claude Code", "Claude"),
        ("codex", "Codex", "Codex"),
    ] {
        add_path(
            &mut paths,
            &format!("/api/{provider_slug}/sandbox"),
            "get",
            op(
                "Auth & Setup",
                &format!("get{op_prefix}SandboxAvailability"),
                &format!("Kiểm tra khả dụng sandbox bwrap cho {tag_label}"),
                "Trả về supported=true chỉ trên Linux khi tìm thấy bwrap.",
                vec![],
                None,
                json_ok_schema(schema_ref("CliSandboxAvailability")),
            ),
        );
        add_path(
            &mut paths,
            &format!("/api/{provider_slug}/sandbox/accounts"),
            "get",
            op(
                "Auth & Setup",
                &format!("list{op_prefix}SandboxAccounts"),
                &format!("Danh sách tài khoản sandbox {tag_label}"),
                "Trả về danh sách CliSandboxAccount kèm trạng thái đăng nhập thật của từng tài khoản (không đọc từ Main).",
                vec![],
                None,
                json_ok_schema(json!({
                    "type": "array",
                    "items": schema_ref("CliSandboxAccount")
                })),
            ),
        );
        add_path(
            &mut paths,
            &format!("/api/{provider_slug}/sandbox/accounts"),
            "post",
            op(
                "Auth & Setup",
                &format!("create{op_prefix}SandboxAccount"),
                &format!("Tạo tài khoản sandbox {tag_label}"),
                "Sinh id `sb-`+12 hex, kiểm tra nhãn không trùng trong provider, tạo thư mục profile 0700 và seed cấu hình; lỗi thì rollback bản ghi và thư mục.",
                vec![],
                Some(json_body(
                    schema_ref("CliSandboxCreateRequest"),
                    json!({ "label": "Công việc" }),
                )),
                json_ok_schema(schema_ref("CliSandboxAccount")),
            ),
        );
        add_path(
            &mut paths,
            &format!("/api/{provider_slug}/sandbox/accounts/{{id}}"),
            "patch",
            op(
                "Auth & Setup",
                &format!("update{op_prefix}SandboxAccount"),
                &format!("Đổi tên hoặc cờ chia sẻ git/ssh của tài khoản sandbox {tag_label}"),
                "Đổi cờ chia sẻ bị từ chối 409 khi còn lượt chat chạy; nếu đổi thì dừng tiến trình để lần sau dựng lại bind mới.",
                vec![p_param("id", "string", "Id tài khoản sandbox (`sb-...`)")],
                Some(json_body(
                    schema_ref("CliSandboxUpdateRequest"),
                    json!({ "label": "Công việc mới", "shareGit": true, "shareSsh": false }),
                )),
                json_ok_schema(schema_ref("CliSandboxAccount")),
            ),
        );
        add_path(
            &mut paths,
            &format!("/api/{provider_slug}/sandbox/accounts/{{id}}"),
            "delete",
            op(
                "Auth & Setup",
                &format!("delete{op_prefix}SandboxAccount"),
                &format!("Xóa tài khoản sandbox {tag_label}"),
                "Thứ tự: 409 nếu còn lượt chạy -> dừng tiến trình -> quên cache auth -> xóa profile (xóa cùng transcript bên trong) -> xóa bản ghi + liên kết -> làm mới watcher.",
                vec![p_param("id", "string", "Id tài khoản sandbox (`sb-...`)")],
                None,
                json_ok_schema(schema_ref("CliSandboxDeleteResponse")),
            ),
        );
    }
    add_path(
        &mut paths,
        "/api/setup/status",
        "get",
        op(
            "Auth & Setup",
            "getSetupStatus",
            "Trạng thái khởi tạo công cụ & workspace",
            "Trả về tools, completed, workspaceRoot, workspaceReady.",
            vec![],
            None,
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/setup/install",
        "post",
        op(
            "Auth & Setup",
            "installSetupTool",
            "Cài đặt CLI agy hoặc claude trên server",
            "tool: agy | claude.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["tool"], "properties": { "tool": { "type": "string", "enum": ["agy", "claude"] } } }),
                json!({ "tool": "claude" }),
            )),
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/setup/select",
        "post",
        op(
            "Auth & Setup",
            "selectSetupClis",
            "Lưu danh sách CLI đã chọn",
            "clis: mảng tên CLI.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["clis"], "properties": { "clis": { "type": "array", "items": { "type": "string" } } } }),
                json!({ "clis": ["agy", "claude"] }),
            )),
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/setup/workspace",
        "post",
        op(
            "Auth & Setup",
            "setSetupWorkspace",
            "Đặt thư mục gốc workspace",
            "Đường dẫn tuyệt đối, tồn tại trên đĩa.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["path"], "properties": { "path": { "type": "string" } } }),
                json!({ "path": "/home/john/Documents/muop-ecosystem" }),
            )),
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/setup/tool-path",
        "post",
        op(
            "Auth & Setup",
            "setSetupToolPath",
            "Đặt đường dẫn binary thủ công cho công cụ",
            "Để rỗng path để dò lại bằng which.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["tool", "path"], "properties": { "tool": { "type": "string" }, "path": { "type": "string" } } }),
                json!({ "tool": "agy", "path": "/home/john/.local/bin/agy" }),
            )),
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/setup/complete",
        "post",
        op(
            "Auth & Setup",
            "completeSetup",
            "Đánh dấu hoàn tất wizard khởi tạo",
            "Yêu cầu workspaceReady = true.",
            vec![],
            None,
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/verify/start",
        "post",
        op(
            "Auth & Setup",
            "startVerifyJob",
            "Khởi chạy job kiểm tra dự án (MCP verify)",
            "Chạy build/test/analyze tự động cho projectPath.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["projectPath"], "properties": { "projectPath": { "type": "string" } } }),
                json!({ "projectPath": "/path/to/project" }),
            )),
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/verify/status",
        "get",
        op(
            "Auth & Setup",
            "getVerifyJobStatus",
            "Kiểm tra trạng thái job verify theo id",
            "Trả về log và kết quả của job.",
            vec![q_param("id", "string", true, "ID job verify")],
            None,
            json_ok_schema(json!({ "type": "object" })),
        ),
    );
    add_path(
        &mut paths,
        "/api/verify/cancel",
        "post",
        op(
            "Auth & Setup",
            "cancelVerifyJob",
            "Hủy job verify đang chạy",
            "Dừng job kiểm tra theo id.",
            vec![],
            Some(json_body(
                json!({ "type": "object", "required": ["id"], "properties": { "id": { "type": "string" } } }),
                json!({ "id": "verify-1" }),
            )),
            json_ok_schema(json!({ "type": "object" })),
        ),
    );

    // --- 13. Update (OTA) ---
    add_path(
        &mut paths,
        "/api/update/status",
        "get",
        op(
            "Update",
            "getUpdateStatus",
            "Đọc trạng thái cập nhật OTA hiện tại",
            "Đọc trạng thái đã lưu trong DB và tiến độ tải trong RAM, không gọi mạng.",
            vec![],
            None,
            json_ok_schema(schema_ref("UpdateStatus")),
        ),
    );
    add_path(
        &mut paths,
        "/api/update/check",
        "post",
        op(
            "Update",
            "checkUpdate",
            "Kiểm tra bản cập nhật mới từ máy chủ phát hành",
            "Tải latest.json và latest.json.sig, xác minh chữ ký Ed25519 và cập nhật trạng thái.",
            vec![],
            None,
            json_ok_schema(schema_ref("UpdateStatus")),
        ),
    );
    add_path(
        &mut paths,
        "/api/update/download",
        "post",
        op(
            "Update",
            "downloadUpdate",
            "Bắt đầu tải nền gói cập nhật",
            "Khởi chạy job tải duy nhất bằng curl -fL -C -, trả ngay state=downloading và phát tiến độ qua socket update:status.",
            vec![],
            None,
            json_ok_schema(schema_ref("UpdateStatus")),
        ),
    );
    add_path(
        &mut paths,
        "/api/update/cancel",
        "post",
        op(
            "Update",
            "cancelUpdate",
            "Hủy tải hoặc hủy gói cập nhật đang sẵn sàng",
            "Dừng tiến trình curl nếu đang tải hoặc xóa gói ở trạng thái ready.",
            vec![],
            None,
            json_ok_schema(schema_ref("UpdateStatus")),
        ),
    );
    add_path(
        &mut paths,
        "/api/update/apply",
        "post",
        op(
            "Update",
            "applyUpdate",
            "Cài đặt bản cập nhật đã tải (tách rời, có rollback)",
            "Kiểm tra lượt chat/kế hoạch PM đang chạy (HTTP 409 nếu không force), yêu cầu mật khẩu sudo khi cần (needsPassword=true), chạy apply.sh tách rời.",
            vec![],
            Some(json_body(
                schema_ref("UpdateApplyRequest"),
                json!({ "password": "", "savePassword": false, "force": false }),
            )),
            json_ok_schema(schema_ref("UpdateApplyResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/update/config",
        "get",
        op(
            "Update",
            "getUpdateConfig",
            "Đọc cấu hình cập nhật OTA",
            "Trả về url và autoCheck.",
            vec![],
            None,
            json_ok_schema(schema_ref("UpdateConfig")),
        ),
    );
    add_path(
        &mut paths,
        "/api/update/config",
        "post",
        op(
            "Update",
            "setUpdateConfig",
            "Lưu cấu hình cập nhật OTA",
            "Validate URL http/https (bỏ dấu / cuối) và lưu vào app_settings.",
            vec![],
            Some(json_body(
                schema_ref("UpdateConfig"),
                json!({ "url": "https://dl.muop.vn", "autoCheck": true }),
            )),
            json_ok_schema(schema_ref("UpdateConfig")),
        ),
    );

    // --- 14. Wake-on-LAN ---
    add_path(
        &mut paths,
        "/api/wake/info",
        "get",
        op(
            "Wake-on-LAN",
            "getWakeInfo",
            "Thông tin card mạng (NIC) để đánh thức từ xa",
            "Trả danh sách NIC thật có IPv4 (loại lo, docker*, veth*, br-*, virbr*, wt*) kèm MAC phần cứng, IP, địa chỉ broadcast, loại card (ethernet/wifi/unknown), cờ MAC riêng tư và gợi ý trạng thái WoL (enabled/disabled/unknown; Wi-Fi luôn là unknown).",
            vec![],
            None,
            json_ok_schema(schema_ref("WakeInfoResponse")),
        ),
    );
    add_path(
        &mut paths,
        "/api/wake",
        "post",
        op(
            "Wake-on-LAN",
            "sendWakePacket",
            "Gửi gói đánh thức Wake-on-LAN (magic packet)",
            "Kiểm tra định dạng MAC (6 byte hex ngăn cách bởi ':' hoặc '-'), dựng magic packet 102 byte (6×0xFF + 16×MAC) và gửi UDP broadcast tới 255.255.255.255 cùng broadcast của từng subnet LAN trên cổng 9 và 7 (hoặc broadcast/port chỉ định).",
            vec![],
            Some(json_body(
                schema_ref("WakeSendRequest"),
                json!({
                    "mac": "70:85:c2:3c:f5:1d",
                    "broadcast": "192.168.31.255",
                    "port": 9
                }),
            )),
            json_ok_schema(schema_ref("WakeSendResponse")),
        ),
    );

    json!({
        "openapi": "3.0.3",
        "info": {
            "title": "Mướp Agent Server API",
            "version": env!("CARGO_PKG_VERSION"),
            "description": "REST API (JSON camelCase, tối đa 64MB body, CORS mở trong LAN) và giao thức Socket.IO v4 thời gian thực của Mướp Agent Monitor.",
            "contact": {
                "name": "muop-agent"
            }
        },
        "servers": servers,
        "tags": [
            { "name": "Meta & Health", "description": "Kiểm tra kết nối, metadata, streams và quota model" },
            { "name": "Sessions & History", "description": "Danh sách, chi tiết, phân trang và model của conversation" },
            { "name": "Chat & Scheduling", "description": "Gửi/dừng lượt chat, hẹn giờ, tự gửi lại và chế độ quyền" },
            { "name": "Projects & Trash", "description": "Quản lý project, agent/extension, MCP tools và Thùng rác" },
            { "name": "Git", "description": "Lịch sử commit, trạng thái thay đổi và git push" },
            { "name": "Plans & Interactions", "description": "Duyệt kế hoạch (Plan) và trả lời câu hỏi AI" },
            { "name": "Files & FS Ops", "description": "Đọc tệp trong workspace" },
            { "name": "LSP & Code", "description": "Go to definition, references, hover, symbols và semantic tokens" },
            { "name": "SSH, SFTP & Processes", "description": "Quản lý máy SSH, SFTP và tiến trình CPU/RAM" },
            { "name": "Docker & Screen", "description": "Quản lý container Docker qua SSH và luồng chia sẻ màn hình" },
            { "name": "Auth & Setup", "description": "Đăng nhập agy/Claude, wizard khởi tạo và job verify" },
            { "name": "Update", "description": "Cập nhật OTA cho máy chủ và giao diện (Linux, macOS)" },
            { "name": "Wake-on-LAN", "description": "Thông tin card mạng (NIC) và gửi gói đánh thức Wake-on-LAN" }
        ],
        "paths": Value::Object(paths),
        "components": {
            "schemas": build_schemas()
        },
        "x-socketio-events": {
            "namespace": "/",
            "transport": "websocket",
            "clientToServer": [
                { "event": "request-sessions", "payload": null, "ack": "Phát sessions:list" },
                { "event": "request-meta", "payload": null, "ack": "Phát meta:update" },
                { "event": "chat:send", "payload": "ChatSendRequest", "ack": "ChatSendResponse" },
                { "event": "chat:stop", "payload": "{ conversationId }", "ack": "{ ok, stopped }" },
                { "event": "conversation:watch", "payload": "{ conversationId, viewId, cursor? }", "ack": "{ ok, rootId, viewId, mode, throughCursor, syncId, error?, errorCode? }; vào room conversation:<rootId> trước khi chốt cursor, rồi tải trang bằng GET /api/conversation/sync. Mỗi socket một ChatView: đăng ký mới thay đăng ký cũ" },
                { "event": "conversation:unwatch", "payload": "{ conversationId, viewId }", "ack": "{ ok, viewId }; chỉ rời đúng đăng ký của viewId" },
                { "event": "conversation:head", "payload": "{ conversationId, viewId }", "ack": "{ ok, rootId, throughCursor }; đối soát mốc hiện tại sau khi áp dụng bộ đệm" },
                { "event": "ssh:open", "payload": "{ hostId, cols, rows }", "ack": "{ ok, sessionId, error }" },
                { "event": "ssh:attach", "payload": "{ sessionId }", "ack": "{ ok, sessionId, hostName, buffer }" },
                { "event": "docker:logs:open", "payload": "{ sessionId, containerId, tail }", "ack": "{ ok, streamId, error }" },
                { "event": "explore:watch", "payload": "{ path }", "ack": "{ ok, room, error }" }
            ],
            "serverToClient": [
                { "event": "sessions:list", "payload": "{ sessions: [SessionSummary] }" },
                { "event": "meta:update", "payload": "MetaPayload" },
                { "event": "session:summary", "payload": "SessionSummary (một conversation; kênh chung của sidebar, không có steps)" },
                { "event": "session:removed", "payload": "{ id }" },
                { "event": "conversation:update", "payload": "{ rootId, fromCursor, toCursor, upserts: [AgentStep], removedStepIds: [string], session? } chỉ phát vào room conversation:<rootId>" },
                { "event": "conversation:stream", "payload": "{ rootId, turnId, streamSeq, stream: ChatTurnStreamState } chỉ phát vào room conversation:<rootId>; bỏ gói có streamSeq cũ hơn trong cùng turnId" },
                { "event": "quotas:update", "payload": "QuotaSnapshot" },
                { "event": "codex:auth:update", "payload": "CodexAuthEvent" },
                { "event": "schedule:update", "payload": "[ScheduledSendDto]" },
                { "event": "retry:update", "payload": "[PendingRetryDto]" },
                { "event": "retry:decision:update", "payload": "[RetryDecisionDto]" },
                { "event": "pm:event", "payload": "{ parentConversationId, event: PmEvent }" },
                { "event": "screen:status", "payload": "ScreenStatus" },
                { "event": "update:status", "payload": "UpdateStatus" }
            ]
        }
    })
}

fn add_pm_delegation_paths(paths: &mut Map<String, Value>) {
    let mut after_seq = q_param(
        "afterSeq",
        "integer",
        false,
        "Xác nhận mọi sự kiện đến số thứ tự này.",
    );
    after_seq["schema"] =
        json!({ "type": "integer", "format": "int64", "minimum": 0, "default": 0 });
    let mut timeout = q_param(
        "timeoutSecs",
        "integer",
        false,
        "Số giây chờ khi nhật ký chưa có sự kiện mới.",
    );
    timeout["schema"] = json!({ "type": "integer", "minimum": 0, "maximum": 25, "default": 0 });
    add_path(
        paths, "/api/subagent/detail", "get",
        op(
            "Plans & Interactions", "getSubagentDetail", "Chi tiết đầy đủ một sub-agent",
            "Trả về đầy đủ prompt, token thực thi, model, mức suy nghĩ, live text, actions/steps, file changes có diff và ngữ cảnh PM (nếu có).",
            vec![
                q_param("taskId", "string", false, "ID task điều phối"),
                q_param("childId", "string", false, "ID conversation con của sub-agent"),
                q_param("parentId", "string", false, "ID conversation cha"),
                q_param("laneId", "string", false, "ID lane sub-agent"),
                q_param("planId", "string", false, "ID kế hoạch PM"),
                q_param("planTaskId", "string", false, "ID task trong kế hoạch PM (vd. T1)"),
            ],
            None,
            json_ok_schema(json!({
                "type": "object",
                "required": ["ok", "detail"],
                "properties": {
                    "ok": { "type": "boolean" },
                    "detail": { "type": "object", "description": "SubagentDetailDto đầy đủ." }
                }
            })),
        ),
    );
    add_path(
        paths, "/api/delegation/events", "get",
        op(
            "Plans & Interactions", "getPmEvents", "Nhận và xác nhận sự kiện PM",
            "Trả ngay nếu có sự kiện. Nếu hết thời gian chờ, idle=true. Từ lần chờ rỗng liên tiếp thứ 12, suggestion=yield.",
            vec![q_param("parentId", "string", true, "ID conversation hoặc root"), after_seq, timeout],
            None,
            json_ok_schema(schema_ref("PmEventsResponse")),
        ),
    );
    add_path(
        paths,
        "/api/delegation/quota",
        "get",
        op(
            "Plans & Interactions",
            "getDelegationQuota",
            "Quota từng CLI cho điều phối viên",
            "Chỉ đọc quota đã lưu (không gọi CLI): điều phối viên, mức quota 5h còn lại tối thiểu, quota 5h/tuần từng provider, số task đang chạy, model khả dụng kèm lý do và lời khuyên cân bằng tải. Tool MCP: delegate_quota.",
            vec![q_param("conversationId", "string", true, "ID conversation PM (root hoặc thành viên chuỗi)")],
            None,
            json_ok_schema(json!({
                "type": "object",
                "required": ["ok", "coordinatorModel", "ceilingPct", "providers", "models", "advice"],
                "properties": {
                    "ok": { "type": "boolean" },
                    "coordinatorModel": { "type": "string" },
                    "ceilingPct": { "type": "integer" },
                    "providers": { "type": "array", "items": { "type": "object" } },
                    "models": { "type": "array", "items": { "type": "object" } },
                    "advice": { "type": "array", "items": { "type": "string" } }
                }
            })),
        ),
    );
    let plan_response = json!({
        "type": "object",
        "required": ["ok", "plan"],
        "properties": {
            "ok": { "type": "boolean" },
            "plan": { "type": "object", "description": "Kế hoạch PM cập nhật, gồm tasks và trạng thái thực thi." }
        }
    });
    let routes = [
        (
            "/api/delegation/plan/add-task",
            "addPmTask",
            "Thêm hoặc thay thế task",
            "replaces là ID task lỗi hoặc bị chặn trong kế hoạch.",
            json!({
                "type": "object", "required": ["planId", "task"],
                "properties": { "planId": { "type": "string" }, "task": schema_ref("PmPlanTaskInput"), "replaces": { "type": "string" } }
            }),
            json!({ "planId": "plan-123", "task": { "id": "T2", "title": "Sửa lỗi phân trang", "prompt": "Sửa truy vấn phân trang" }, "replaces": "T1" }),
            plan_response.clone(),
        ),
        (
            "/api/delegation/plan/edit-task",
            "editPmTask",
            "Sửa một task chưa khởi chạy của kế hoạch đang chạy",
            "Chỉ task planned của kế hoạch executing/needs_fix. Trường không gửi thì giữ nguyên; model rỗng bị từ chối (400); model cùng CLI điều phối viên dưới mức quota tối thiểu bị 409.",
            json!({
                "type": "object", "required": ["planId", "task"],
                "properties": { "planId": { "type": "string" }, "task": { "type": "object", "required": ["id"], "properties": {
                    "id": { "type": "string" }, "title": { "type": "string" }, "role": { "type": "string" }, "model": { "type": "string" },
                    "scopeFiles": { "type": "array", "items": { "type": "string" } }, "dependsOn": { "type": "array", "items": { "type": "string" } },
                    "prompt": { "type": "string" }, "acceptanceCriteria": { "type": "array", "items": { "type": "string" } },
                    "estimatedComplexity": { "type": "string", "enum": ["small", "medium", "large"] } } } }
            }),
            json!({ "planId": "plan-123", "task": { "id": "T3", "model": "codex:gpt-6.2-sol-high", "prompt": "Prompt đã chỉnh" } }),
            plan_response.clone(),
        ),
        (
            "/api/delegation/plan/task-note",
            "setPmPlanTaskNote",
            "Ghi chú một bước của kế hoạch chờ duyệt",
            "Chỉ khi kế hoạch đang pending_approval. note rỗng = xóa ghi chú; tối đa 2000 ký tự.",
            json!({
                "type": "object", "required": ["planId", "planTaskId"],
                "properties": { "planId": { "type": "string" }, "planTaskId": { "type": "string" }, "note": { "type": "string" } }
            }),
            json!({ "planId": "plan-123", "planTaskId": "T2", "note": "Giữ nguyên schema" }),
            plan_response.clone(),
        ),
        (
            "/api/delegation/plan/request-revision",
            "requestPmPlanRevision",
            "Yêu cầu điều phối viên sửa kế hoạch",
            "Gửi các ghi chú đang mở và generalNote; cần ít nhất một trong hai. Phát sự kiện plan_revision_requested (đánh thức điều phối viên).",
            json!({
                "type": "object", "required": ["planId"],
                "properties": { "planId": { "type": "string" }, "generalNote": { "type": "string" } }
            }),
            json!({ "planId": "plan-123", "generalNote": "Rút gọn số bước" }),
            plan_response.clone(),
        ),
        (
            "/api/delegation/plan/edit",
            "editPmPlan",
            "Sửa kế hoạch đang chờ duyệt",
            "Nguyên tử: lỗi thì không ghi gì. tasks upsert theo id (task mới cần title và prompt), removeTaskIds xóa task, replies ghi phản hồi cho ghi chú. Thành công tăng revision và phát plan_revised.",
            json!({
                "type": "object", "required": ["planId"],
                "properties": {
                    "planId": { "type": "string" },
                    "goal": { "type": "string" },
                    "assumptions": { "type": "array", "items": { "type": "string" } },
                    "verificationSteps": { "type": "array", "items": { "type": "string" } },
                    "tasks": { "type": "array", "items": { "type": "object", "required": ["id"] } },
                    "removeTaskIds": { "type": "array", "items": { "type": "string" } },
                    "replies": { "type": "array", "items": { "type": "object", "properties": { "planTaskId": { "type": "string" }, "reply": { "type": "string" } } } }
                }
            }),
            json!({ "planId": "plan-123", "tasks": [{ "id": "T2", "title": "Sửa T2" }], "replies": [{ "planTaskId": "T2", "reply": "Đã sửa" }] }),
            plan_response.clone(),
        ),
        (
            "/api/delegation/task/skip",
            "skipPmTask",
            "Bỏ qua task",
            "unblockDependents=true cho phép các task phụ thuộc tiếp tục khi đủ điều kiện.",
            json!({
                "type": "object", "required": ["planId", "planTaskId", "reason", "unblockDependents"],
                "properties": { "planId": { "type": "string" }, "planTaskId": { "type": "string" }, "reason": { "type": "string" }, "unblockDependents": { "type": "boolean" } }
            }),
            json!({ "planId": "plan-123", "planTaskId": "T2", "reason": "Task tùy chọn", "unblockDependents": true }),
            plan_response.clone(),
        ),
        (
            "/api/delegation/plan/verify-report",
            "reportPmVerification",
            "Nộp kết quả kiểm chứng",
            "failedTasks chứa ID task trong kế hoạch. Khi verdict=pass, danh sách phải rỗng.",
            json!({
                "type": "object", "required": ["planId", "verdict", "notes", "failedTasks"],
                "properties": {
                    "planId": { "type": "string" }, "verdict": { "type": "string", "enum": ["pass", "fail"] },
                    "notes": { "type": "string" }, "failedTasks": { "type": "array", "items": { "type": "string" } }
                }
            }),
            json!({ "planId": "plan-123", "verdict": "pass", "notes": "Các kiểm tra đã đạt", "failedTasks": [] }),
            plan_response,
        ),
        (
            "/api/delegation/coordinator/switch",
            "switchPmCoordinator",
            "Đổi điều phối viên PM",
            "Dừng điều phối viên hiện tại (không dừng worker con), gửi prompt chuyển giao (trạng thái kế hoạch, mốc ack, sự kiện gần nhất, parentConversationId của kế hoạch) tới model mới. Trả 409 khi không có kế hoạch PM đang hoạt động hoặc điều phối viên cũ chưa dừng, 400 khi model không hợp lệ.",
            json!({
                "type": "object", "required": ["conversationId", "model"],
                "properties": {
                    "conversationId": { "type": "string", "description": "Root hoặc thành viên của chuỗi conversation PM" },
                    "model": { "type": "string", "description": "Model có trong danh sách hiện có, ví dụ claude-cli:claude-haiku-5-5" },
                    "reason": { "type": "string", "description": "Lý do đổi; mặc định: không còn phản hồi / hết quota" },
                    "clientMessageId": { "type": "string", "description": "Khử trùng khi gửi lại cùng yêu cầu" }
                }
            }),
            json!({ "conversationId": "root-123", "model": "claude-cli:claude-haiku-5-5", "reason": "Codex hết quota" }),
            json!({
                "type": "object", "required": ["ok", "conversationId", "model", "plan", "stopped"],
                "properties": {
                    "ok": { "type": "boolean" },
                    "conversationId": { "type": "string", "description": "Root của chuỗi" },
                    "model": { "type": "string" },
                    "plan": { "type": "object", "description": "Kế hoạch PM đang hoạt động" },
                    "stopped": { "type": "boolean", "description": "Có lượt của điều phối viên cũ bị dừng" },
                    "duplicate": { "type": "boolean", "description": "Trùng clientMessageId đã xử lý: không dừng, không gửi lại" }
                }
            }),
        ),
        (
            "/api/delegation/reply",
            "replyDelegatedTask",
            "Tiếp tục cùng sub-agent",
            "model là tùy chọn và phải thuộc cùng provider để tiếp tục conversation của worker.",
            json!({
                "type": "object", "required": ["taskId", "prompt"],
                "properties": { "taskId": { "type": "string" }, "prompt": { "type": "string" }, "model": { "type": "string", "nullable": true } }
            }),
            json!({ "taskId": "dt-123", "prompt": "Sửa kiểm tra còn lỗi", "model": "claude-cli:sonnet" }),
            json!({
                "type": "object", "required": ["ok", "task", "status"],
                "properties": { "ok": { "type": "boolean" }, "task": { "type": "object" }, "status": { "type": "string" } }
            }),
        ),
    ];
    for (path, operation_id, summary, description, request, example, response) in routes {
        add_path(
            paths,
            path,
            "post",
            op(
                "Plans & Interactions",
                operation_id,
                summary,
                description,
                vec![],
                Some(json_body(request, example)),
                json_ok_schema(response),
            ),
        );
    }
}

fn add_path(paths: &mut Map<String, Value>, path: &str, method: &str, operation: Value) {
    let entry = paths
        .entry(path.to_string())
        .or_insert_with(|| Value::Object(Map::new()));
    if let Value::Object(map) = entry {
        map.insert(method.to_string(), operation);
    }
}

#[allow(clippy::too_many_arguments)]
fn op(
    tag: &str,
    operation_id: &str,
    summary: &str,
    description: &str,
    parameters: Vec<Value>,
    request_body: Option<Value>,
    ok_response: Value,
) -> Value {
    let mut map = Map::new();
    map.insert("tags".into(), json!([tag]));
    map.insert("operationId".into(), json!(operation_id));
    map.insert("summary".into(), json!(summary));
    map.insert("description".into(), json!(description));
    if !parameters.is_empty() {
        map.insert("parameters".into(), Value::Array(parameters));
    }
    if let Some(body) = request_body {
        map.insert("requestBody".into(), body);
    }
    map.insert(
        "responses".into(),
        json!({
            "200": ok_response,
            "400": {
                "description": "Yêu cầu không hợp lệ",
                "content": { "application/json": { "schema": schema_ref("ErrorResponse") } }
            }
        }),
    );
    Value::Object(map)
}

fn q_param(name: &str, typ: &str, required: bool, description: &str) -> Value {
    json!({
        "name": name,
        "in": "query",
        "required": required,
        "description": description,
        "schema": { "type": typ }
    })
}

fn p_param(name: &str, typ: &str, description: &str) -> Value {
    json!({
        "name": name,
        "in": "path",
        "required": true,
        "description": description,
        "schema": { "type": typ }
    })
}

fn json_body(schema: Value, example: Value) -> Value {
    json!({
        "required": true,
        "content": {
            "application/json": {
                "schema": schema,
                "example": example
            }
        }
    })
}

fn json_ok_schema(schema: Value) -> Value {
    json!({
        "description": "Thành công",
        "content": {
            "application/json": {
                "schema": schema
            }
        }
    })
}

fn file_operation_response(mut properties: Value) -> Value {
    properties["ok"] = json!({ "type": "boolean" });
    properties["error"] = json!({ "type": "string" });
    properties["errorCode"] = json!({ "type": "string" });
    let mut response = json_ok_schema(json!({ "type": "object", "properties": properties }));
    response["description"] = json!("Kết quả thao tác, ok=false nếu có lỗi nghiệp vụ");
    response
}

fn binary_ok(mime: &str) -> Value {
    json!({
        "description": "Dữ liệu nhị phân / luồng",
        "content": {
            mime: {
                "schema": { "type": "string", "format": "binary" }
            }
        }
    })
}

fn schema_ref(name: &str) -> Value {
    json!({ "$ref": format!("#/components/schemas/{name}") })
}

fn build_schemas() -> Value {
    let mut s = Map::new();
    let mut put = |name: &str, schema: Value| {
        s.insert(name.to_string(), schema);
    };

    put(
        "PmPlanTaskInput",
        super::delegation::pm_plan_task_input_schema(),
    );
    put(
        "PmEvent",
        json!({
            "type": "object",
            "required": ["seq", "parentConversationId", "planId", "kind", "taskId", "createdAt", "payload"],
            "properties": {
                "seq": { "type": "integer", "format": "int64" },
                "parentConversationId": { "type": "string" },
                "planId": { "type": "string" },
                "kind": { "type": "string", "enum": [
                    "plan_approved", "plan_rejected", "task_started", "task_completed", "task_failed", "task_blocked",
                    "task_fallback", "task_cancelled", "task_superseded", "task_skipped", "decision_required",
                    "verify_requested", "plan_closed", "coordinator_changed",
                    "plan_revision_requested", "plan_revised", "health_check"
                ] },
                "taskId": { "type": "string" },
                "createdAt": { "type": "string", "format": "date-time" },
                "payload": { "type": "object" }
            }
        }),
    );
    put(
        "PmEventsResponse",
        json!({
            "type": "object",
            "required": ["ok", "events", "nextSeq", "idle", "idlePolls", "suggestion", "running", "pendingDecisions", "tasks"],
            "properties": {
                "ok": { "type": "boolean" },
                "events": { "type": "array", "items": schema_ref("PmEvent") },
                "nextSeq": { "type": "integer", "format": "int64" },
                "idle": { "type": "boolean" },
                "idlePolls": { "type": "integer", "minimum": 0 },
                "suggestion": { "type": "string", "enum": ["", "yield"] },
                "running": { "type": "integer", "minimum": 0 },
                "pendingDecisions": { "type": "array", "items": {
                    "type": "object",
                    "properties": {
                        "planTaskId": { "type": "string" }, "taskId": { "type": "string" },
                        "failureKind": { "type": "string" }, "error": { "type": "string" }
                    }
                } },
                "tasks": { "type": "array", "items": {
                    "type": "object",
                    "properties": {
                        "planTaskId": { "type": "string" }, "taskId": { "type": "string" }, "title": { "type": "string" },
                        "status": { "type": "string" }, "model": { "type": "string" }
                    }
                } }
            }
        }),
    );

    put(
        "OkResponse",
        json!({
            "type": "object",
            "properties": {
                "ok": { "type": "boolean" },
                "error": { "type": "string" }
            }
        }),
    );
    put(
        "ErrorResponse",
        json!({
            "type": "object",
            "properties": {
                "ok": { "type": "boolean", "example": false },
                "error": { "type": "string" }
            }
        }),
    );
    put(
        "ConversationIdRequest",
        json!({
            "type": "object",
            "required": ["conversationId"],
            "properties": {
                "conversationId": { "type": "string" }
            }
        }),
    );
    put(
        "PingResponse",
        json!({
            "type": "object",
            "properties": {
                "status": { "type": "string", "example": "ok" },
                "app": { "type": "string" },
                "engine": { "type": "string" },
                "hostname": { "type": "string" },
                "ips": { "type": "array", "items": { "type": "string" } },
                "port": { "type": "integer" },
                "timestamp": { "type": "string", "format": "date-time" }
            }
        }),
    );
    put(
        "MetaPayload",
        json!({
            "type": "object",
            "properties": {
                "projects": { "type": "array", "items": { "type": "object" } },
                "availableModels": { "type": "array", "items": { "type": "string" } },
                "effortLevels": { "type": "array", "items": { "type": "string" } },
                "modelLabels": { "type": "object", "additionalProperties": { "type": "string" } },
                "modelContextLimits": { "type": "object", "additionalProperties": { "type": "integer" } },
                "hostname": { "type": "string" },
                "lanIps": { "type": "array", "items": { "type": "string" } },
                "port": { "type": "integer" },
                "timestamp": { "type": "string" }
            }
        }),
    );
    put(
        "QuotaBucket",
        json!({
            "type": "object",
            "properties": {
                "bucketId": { "type": "string" },
                "displayName": { "type": "string" },
                "remainingPercent": { "type": "number" },
                "resetTime": { "type": "string" }
            }
        }),
    );
    put(
        "QuotaGroup",
        json!({
            "type": "object",
            "properties": {
                "displayName": { "type": "string" },
                "description": { "type": "string" },
                "buckets": { "type": "array", "items": schema_ref("QuotaBucket") }
            }
        }),
    );
    put(
        "QuotaReport",
        json!({
            "type": "object",
            "properties": {
                "provider": { "type": "string" },
                "groups": { "type": "array", "items": schema_ref("QuotaGroup") },
                "error": { "type": "string" }
            }
        }),
    );
    put(
        "QuotaSnapshot",
        json!({
            "type": "object",
            "properties": {
                "agy": schema_ref("QuotaReport"),
                "claude": schema_ref("QuotaReport"),
                "codex": {
                    "description": "Báo cáo Codex gần nhất đã biết. Có sau GET /api/quota* hoặc notification rate limit; watcher chat chưa gộp Codex nên có thể vắng.",
                    "allOf": [schema_ref("QuotaReport")]
                }
            }
        }),
    );
    put(
        "CliQuotaOverviewItem",
        json!({
            "type": "object",
            "properties": {
                "id": { "type": "string" },
                "provider": { "type": "string", "enum": ["agy", "claude", "codex"] },
                "cliName": { "type": "string" },
                "environment": { "type": "string", "enum": ["Main", "Sandbox"] },
                "accountId": { "type": "string" },
                "accountLabel": { "type": "string" },
                "account": { "type": "string" },
                "plan": { "type": "string" },
                "loggedIn": { "type": "boolean" },
                "enabled": { "type": "boolean" },
                "groups": { "type": "array", "items": schema_ref("QuotaGroup") },
                "error": { "type": "string" },
                "verificationUrl": { "type": "string" }
            }
        }),
    );
    put(
        "QuotaOverviewResponse",
        json!({
            "type": "object",
            "properties": {
                "items": { "type": "array", "items": schema_ref("CliQuotaOverviewItem") }
            }
        }),
    );
    put(
        "CodexAuthEvent",
        json!({
            "type": "object",
            "description": "Trạng thái đăng nhập Codex. phase: idle | logged_out | waiting_login | logged_in | cancelled | failed.",
            "properties": {
                "ok": { "type": "boolean" },
                "phase": { "type": "string" },
                "loggedIn": { "type": "boolean" },
                "email": { "type": "string" },
                "planType": { "type": "string" },
                "loginUrl": { "type": "string" },
                "error": { "type": "string" }
            }
        }),
    );
    put(
        "SessionSummary",
        json!({
            "type": "object",
            "properties": {
                "id": { "type": "string" },
                "title": { "type": "string" },
                "projectName": { "type": "string" },
                "projectPath": { "type": "string" },
                "status": { "type": "string" },
                "source": { "type": "string" },
                "updatedAt": { "type": "string" },
                "agyAccountId": { "type": "string" },
                "cliAccountId": { "type": "string" }
            }
        }),
    );
    put(
        "AgentStep",
        json!({
            "type": "object",
            "properties": {
                "stepIndex": { "type": "integer" },
                "type": { "type": "string" },
                "status": { "type": "string" },
                "content": { "type": "string" },
                "thinking": { "type": "string" },
                "agentName": { "type": "string" },
                "inputTokens": { "type": "integer" },
                "outputTokens": { "type": "integer" },
                "stepId": { "type": "string", "description": "ID ổn định theo thành viên và bản ghi nguồn, giữ nguyên khi nội dung đổi (có trong dữ liệu của /api/conversation/sync và conversation:update)" },
                "clientMessageId": { "type": "string", "description": "Mã tin nhắn của app, chỉ có trên bước người dùng đã khớp bản ghi gửi" }
            }
        }),
    );
    put(
        "ConversationSyncPage",
        json!({
            "type": "object",
            "properties": {
                "ok": { "type": "boolean" },
                "rootId": { "type": "string" },
                "mode": { "type": "string", "enum": ["latest", "delta"] },
                "throughCursor": { "type": "string" },
                "upserts": { "type": "array", "items": schema_ref("AgentStep") },
                "removedStepIds": { "type": "array", "items": { "type": "string" } },
                "session": { "type": "object", "description": "ConversationSession không có steps (chỉ trang cuối)" },
                "stream": { "type": "object", "nullable": true, "description": "ChatTurnStreamState tại mốc đã chốt" },
                "hasMore": { "type": "boolean" },
                "nextPageToken": { "type": "string" },
                "error": { "type": "string" },
                "errorCode": { "type": "string", "enum": ["not_found", "sync_expired", "invalid_page", "sync_failed"] }
            }
        }),
    );
    put(
        "ConversationSession",
        json!({
            "type": "object",
            "properties": {
                "id": { "type": "string" },
                "title": { "type": "string" },
                "status": { "type": "string" },
                "projectPath": { "type": "string" },
                "selectedModel": { "type": "string" },
                "contextTokens": { "type": "integer" },
                "agyAccountId": { "type": "string" },
                "cliAccountId": { "type": "string" },
                "steps": { "type": "array", "items": schema_ref("AgentStep") }
            }
        }),
    );
    put(
        "SessionStepsPageResponse",
        json!({
            "type": "object",
            "properties": {
                "sessionId": { "type": "string" },
                "steps": { "type": "array", "items": schema_ref("AgentStep") },
                "hasMore": { "type": "boolean" },
                "earliestStepIndex": { "type": "integer" },
                "totalSteps": { "type": "integer" }
            }
        }),
    );
    put(
        "SessionShareResponse",
        json!({
            "type": "object",
            "properties": {
                "sessionId": { "type": "string" },
                "fromStep": { "type": "integer" },
                "page": { "type": "integer" },
                "pageSize": { "type": "integer" },
                "totalPages": { "type": "integer" },
                "hasMore": { "type": "boolean" },
                "steps": { "type": "array", "items": schema_ref("AgentStep") }
            }
        }),
    );
    put(
        "ChatTurnStreamState",
        json!({
            "type": "object",
            "properties": {
                "conversationId": { "type": "string" },
                "projectPath": { "type": "string" },
                "streamingText": { "type": "string" },
                "thinkingText": { "type": "string" },
                "isRunning": { "type": "boolean" },
                "error": { "type": "string" }
            }
        }),
    );
    put(
        "ChatImageAttachment",
        json!({
            "type": "object",
            "required": ["name", "mimeType", "dataBase64"],
            "properties": {
                "name": { "type": "string" },
                "mimeType": { "type": "string" },
                "dataBase64": { "type": "string" }
            }
        }),
    );
    put(
        "ChatSendRequest",
        json!({
            "type": "object",
            "required": ["prompt"],
            "properties": {
                "prompt": { "type": "string" },
                "projectPath": { "type": "string" },
                "conversationId": { "type": "string" },
                "agentName": { "type": "string" },
                "model": { "type": "string" },
                "images": { "type": "array", "items": schema_ref("ChatImageAttachment") },
                "clientMessageId": { "type": "string", "description": "Mã do app tạo cho mỗi ý định gửi; gửi lại cùng mã không tạo lượt trùng, cùng mã khác nội dung trả clientMessageConflict" },
                "pmMode": { "type": "boolean" }
            }
        }),
    );
    put(
        "ChatSendResponse",
        json!({
            "type": "object",
            "properties": {
                "ok": { "type": "boolean" },
                "clientMessageId": { "type": "string" },
                "conversationId": { "type": "string" },
                "rootId": { "type": "string", "description": "Root hiển thị của conversation (room conversation:<rootId>)" },
                "projectPath": { "type": "string" },
                "source": { "type": "string" },
                "delivery": { "type": "string", "enum": ["", "steer", "followUp"] },
                "status": { "type": "string", "enum": ["accepted", "pending", "failed", "unknown"] },
                "error": { "type": "string" },
                "errorCode": { "type": "string" },
                "retryable": { "type": "boolean" },
                "found": { "type": "boolean", "description": "Chỉ có ở message-status: mã đã được server ghi nhận" }
            }
        }),
    );
    put(
        "ChatPermissionRequest",
        json!({
            "type": "object",
            "required": ["conversationId", "requestId", "behavior"],
            "properties": {
                "conversationId": { "type": "string" },
                "requestId": { "type": "string" },
                "behavior": { "type": "string", "enum": ["allow", "deny"] },
                "message": { "type": "string" }
            }
        }),
    );
    put(
        "PermissionModeResponse",
        json!({
            "type": "object",
            "properties": {
                "ok": { "type": "boolean" },
                "provider": { "type": "string" },
                "mode": { "type": "string" },
                "editable": { "type": "boolean" },
                "error": { "type": "string" }
            }
        }),
    );
    put(
        "ChatScheduleRequest",
        json!({
            "type": "object",
            "required": ["conversationId", "prompt", "delaySeconds"],
            "properties": {
                "conversationId": { "type": "string" },
                "projectPath": { "type": "string" },
                "model": { "type": "string" },
                "agentName": { "type": "string" },
                "prompt": { "type": "string" },
                "delaySeconds": { "type": "integer", "minimum": 1, "maximum": 604800 }
            }
        }),
    );
    put(
        "RetryConfigDto",
        json!({
            "type": "object",
            "required": ["conversationId"],
            "properties": {
                "conversationId": { "type": "string" },
                "enabled": { "type": "boolean" },
                "prompt": { "type": "string" },
                "maxAttempts": { "type": "integer" },
                "intervalMinutes": { "type": "integer" },
                "useQuotaReset": { "type": "boolean" }
            }
        }),
    );
    put(
        "CreateProjectRequest",
        json!({
            "type": "object",
            "required": ["name"],
            "properties": {
                "name": { "type": "string" },
                "template": { "type": "string" },
                "description": { "type": "string" }
            }
        }),
    );
    put(
        "ProjectAgentsResponse",
        json!({
            "type": "object",
            "properties": {
                "ok": { "type": "boolean" },
                "projectPath": { "type": "string" },
                "projectName": { "type": "string" },
                "availableAgents": { "type": "array", "items": { "type": "string" } },
                "customAgents": { "type": "array", "items": { "type": "object" } },
                "skills": { "type": "array", "items": { "type": "object" } },
                "rules": { "type": "array", "items": { "type": "object" } },
                "error": { "type": "string" }
            }
        }),
    );
    put(
        "TrashActionRequest",
        json!({
            "type": "object",
            "required": ["kind", "id"],
            "properties": {
                "kind": { "type": "string", "enum": ["conversation", "project"] },
                "id": { "type": "string" }
            }
        }),
    );
    put(
        "TrashListResponse",
        json!({
            "type": "object",
            "properties": {
                "ok": { "type": "boolean" },
                "conversations": { "type": "array", "items": { "type": "object" } },
                "projects": { "type": "array", "items": { "type": "object" } }
            }
        }),
    );
    put(
        "GitHistoryResponse",
        json!({
            "type": "object",
            "properties": {
                "ok": { "type": "boolean" },
                "projectPath": { "type": "string" },
                "currentBranch": { "type": "string" },
                "branches": { "type": "array", "items": { "type": "string" } },
                "totalCommits": { "type": "integer" },
                "commits": { "type": "array", "items": { "type": "object" } },
                "error": { "type": "string" }
            }
        }),
    );
    put(
        "GitStatusResponse",
        json!({
            "type": "object",
            "properties": {
                "ok": { "type": "boolean" },
                "isRepo": { "type": "boolean" },
                "kinds": { "type": "object", "additionalProperties": { "type": "string" } },
                "truncated": { "type": "boolean" },
                "error": { "type": "string" }
            }
        }),
    );
    put(
        "PlanActionRequest",
        json!({
            "type": "object",
            "required": ["conversationId", "action"],
            "properties": {
                "conversationId": { "type": "string" },
                "fileName": { "type": "string" },
                "action": { "type": "string", "enum": ["approve", "reject", "cancel"] },
                "feedback": { "type": "string" },
                "model": { "type": "string" }
            }
        }),
    );
    put(
        "ClaudeInteractionResponse",
        json!({
            "type": "object",
            "required": ["conversationId", "toolUseId"],
            "properties": {
                "conversationId": { "type": "string" },
                "toolUseId": { "type": "string" },
                "projectPath": { "type": "string" },
                "model": { "type": "string" },
                "decision": { "type": "string", "enum": ["approve", "cancel", "feedback"] },
                "feedback": { "type": "string" },
                "answers": { "type": "array", "items": { "type": "object" } }
            }
        }),
    );
    put(
        "FsStatResponse",
        json!({
            "type": "object",
            "properties": {
                "ok": { "type": "boolean" },
                "path": { "type": "string" },
                "name": { "type": "string" },
                "isDir": { "type": "boolean" },
                "size": { "type": "integer" },
                "mtime": { "type": "integer" },
                "mode": { "type": "integer" }
            }
        }),
    );
    put(
        "CodePositionRequest",
        json!({
            "type": "object",
            "required": ["path", "line", "character"],
            "properties": {
                "path": { "type": "string" },
                "line": { "type": "integer" },
                "character": { "type": "integer" }
            }
        }),
    );
    put(
        "SshHostDto",
        json!({
            "type": "object",
            "properties": {
                "id": { "type": "integer" },
                "name": { "type": "string" },
                "host": { "type": "string" },
                "port": { "type": "integer" },
                "username": { "type": "string" },
                "authType": { "type": "string" },
                "builtin": { "type": "boolean" }
            }
        }),
    );
    put(
        "SshHostSaveRequest",
        json!({
            "type": "object",
            "required": ["name", "host", "username", "authType"],
            "properties": {
                "id": { "type": "integer" },
                "name": { "type": "string" },
                "host": { "type": "string" },
                "port": { "type": "integer" },
                "username": { "type": "string" },
                "authType": { "type": "string", "enum": ["password", "key", "local"] },
                "password": { "type": "string" },
                "privateKey": { "type": "string" }
            }
        }),
    );
    put(
        "SshExecRequest",
        json!({
            "type": "object",
            "required": ["hostId", "command"],
            "properties": {
                "hostId": { "type": "integer" },
                "command": { "type": "string" },
                "timeoutSecs": { "type": "integer" },
                "password": { "type": "string" },
                "savePassword": { "type": "boolean" }
            }
        }),
    );
    put(
        "SshExecResponse",
        json!({
            "type": "object",
            "properties": {
                "ok": { "type": "boolean" },
                "exitCode": { "type": "integer" },
                "stdout": { "type": "string" },
                "stderr": { "type": "string" },
                "error": { "type": "string" },
                "needsPassword": { "type": "boolean" },
                "passwordKind": { "type": "string" }
            }
        }),
    );
    put(
        "DockerSessionDto",
        json!({
            "type": "object",
            "properties": {
                "sessionId": { "type": "string" },
                "hostId": { "type": "integer" },
                "hostName": { "type": "string" },
                "connected": { "type": "boolean" },
                "containers": { "type": "array", "items": { "type": "object" } }
            }
        }),
    );
    put(
        "ScreenStatus",
        json!({
            "type": "object",
            "properties": {
                "streaming": { "type": "boolean" },
                "starting": { "type": "boolean" },
                "error": { "type": "string" },
                "height": { "type": "integer" },
                "fps": { "type": "integer" },
                "viewerUrl": { "type": "string" },
                "source": { "type": "string", "enum": ["monitor", "window"] },
                "activeWindow": {
                    "type": "object",
                    "properties": {
                        "id": { "type": "integer" },
                        "title": { "type": "string" },
                        "app": { "type": "string" }
                    }
                }
            }
        }),
    );
    put(
        "AgyAuthEvent",
        json!({
            "type": "object",
            "properties": {
                "ok": { "type": "boolean" },
                "phase": { "type": "string" },
                "loggedIn": { "type": "boolean" },
                "loginUrl": { "type": "string" },
                "error": { "type": "string" }
            }
        }),
    );
    put(
        "ClaudeAuthResponse",
        json!({
            "type": "object",
            "properties": {
                "ok": { "type": "boolean" },
                "loggedIn": { "type": "boolean" },
                "email": { "type": "string" },
                "subscriptionType": { "type": "string" },
                "loginUrl": { "type": "string" },
                "error": { "type": "string" }
            }
        }),
    );
    put(
        "CliSandboxAvailability",
        json!({
            "type": "object",
            "properties": {
                "supported": { "type": "boolean" },
                "bwrapPath": { "type": "string" },
                "reason": { "type": "string" }
            }
        }),
    );
    put(
        "CliSandboxAccount",
        json!({
            "type": "object",
            "properties": {
                "id": { "type": "string" },
                "label": { "type": "string" },
                "provider": { "type": "string", "enum": ["claude-cli", "codex"] },
                "createdAt": { "type": "string" },
                "loggedIn": { "type": "boolean" },
                "email": { "type": "string" },
                "plan": { "type": "string" },
                "shareGit": { "type": "boolean" },
                "shareSsh": { "type": "boolean" },
                "processRunning": { "type": "boolean" },
                "supported": { "type": "boolean" }
            }
        }),
    );
    put(
        "CliSandboxCreateRequest",
        json!({
            "type": "object",
            "required": ["label"],
            "properties": {
                "label": { "type": "string" }
            }
        }),
    );
    put(
        "CliSandboxUpdateRequest",
        json!({
            "type": "object",
            "properties": {
                "label": { "type": "string" },
                "shareGit": { "type": "boolean" },
                "shareSsh": { "type": "boolean" }
            }
        }),
    );
    put(
        "CliSandboxDeleteResponse",
        json!({
            "type": "object",
            "properties": {
                "ok": { "type": "boolean" },
                "id": { "type": "string" },
                "provider": { "type": "string", "enum": ["claude-cli", "codex"] },
                "profileRemoved": { "type": "boolean" },
                "transcriptsRemoved": { "type": "boolean" },
                "message": { "type": "string" }
            }
        }),
    );
    put(
        "UpdateConfig",
        json!({
            "type": "object",
            "properties": {
                "url": { "type": "string" },
                "autoCheck": { "type": "boolean" }
            }
        }),
    );
    put(
        "UpdateStatus",
        json!({
            "type": "object",
            "properties": {
                "ok": { "type": "boolean" },
                "currentVersion": { "type": "string" },
                "platform": { "type": "string", "enum": ["linux", "macos", "other"] },
                "components": {
                    "type": "object",
                    "properties": {
                        "server": { "type": "boolean" },
                        "ui": { "type": "boolean" }
                    }
                },
                "state": {
                    "type": "string",
                    "enum": ["idle", "checking", "available", "downloading", "ready", "installing", "restarting", "failed"]
                },
                "latestVersion": { "type": "string", "nullable": true },
                "notes": { "type": "string" },
                "publishedAt": { "type": "string", "nullable": true },
                "mandatory": { "type": "boolean" },
                "checkedAt": { "type": "string", "nullable": true },
                "progress": {
                    "type": "object",
                    "nullable": true,
                    "properties": {
                        "downloadedBytes": { "type": "integer" },
                        "totalBytes": { "type": "integer" }
                    }
                },
                "error": { "type": "string", "nullable": true },
                "blockedReason": { "type": "string", "nullable": true },
                "apkUrl": { "type": "string", "nullable": true },
                "installCommand": { "type": "string", "nullable": true },
                "config": schema_ref("UpdateConfig")
            }
        }),
    );
    put(
        "UpdateApplyRequest",
        json!({
            "type": "object",
            "properties": {
                "password": { "type": "string" },
                "savePassword": { "type": "boolean" },
                "force": { "type": "boolean" }
            }
        }),
    );
    put(
        "UpdateApplyResponse",
        json!({
            "type": "object",
            "properties": {
                "ok": { "type": "boolean" },
                "needsPassword": { "type": "boolean" },
                "passwordKind": { "type": "string" },
                "blockedReason": { "type": "string" },
                "error": { "type": "string" },
                "status": schema_ref("UpdateStatus")
            }
        }),
    );
    put(
        "WakeNicInfo",
        json!({
            "type": "object",
            "required": ["name", "mac", "ip", "broadcast", "wolHint"],
            "properties": {
                "name": { "type": "string" },
                "mac": { "type": "string" },
                "ip": { "type": "string" },
                "broadcast": { "type": "string" },
                "wolHint": { "type": "string", "enum": ["enabled", "disabled", "unknown"] },
                "kind": { "type": "string", "enum": ["ethernet", "wifi", "unknown"], "description": "Loại card mạng (mặc định 'unknown' khi không xác định được)" },
                "macIsPrivate": { "type": "boolean", "description": "true nếu địa chỉ ether trong ifconfig khác MAC phần cứng (ví dụ Wi-Fi riêng tư trên macOS)" }
            }
        }),
    );
    put(
        "WakeInfoResponse",
        json!({
            "type": "object",
            "required": ["ok", "platform", "hostname", "nics"],
            "properties": {
                "ok": { "type": "boolean" },
                "platform": { "type": "string", "enum": ["linux", "macos", "other"] },
                "hostname": { "type": "string" },
                "nics": { "type": "array", "items": schema_ref("WakeNicInfo") },
                "error": { "type": "string" }
            }
        }),
    );
    put(
        "WakeSendRequest",
        json!({
            "type": "object",
            "required": ["mac"],
            "properties": {
                "mac": { "type": "string", "description": "Địa chỉ MAC 6 byte hex, dùng ':' hoặc '-'" },
                "broadcast": { "type": "string", "description": "Địa chỉ IPv4 broadcast đích (tùy chọn; bỏ trống sẽ gửi tới 255.255.255.255 và broadcast mọi subnet LAN)" },
                "port": { "type": "integer", "minimum": 1, "maximum": 65535, "description": "Cổng UDP đích (tùy chọn; mặc định gửi cả cổng 9 và 7)" }
            }
        }),
    );
    put(
        "WakeSentTarget",
        json!({
            "type": "object",
            "required": ["target", "port"],
            "properties": {
                "target": { "type": "string" },
                "port": { "type": "integer" }
            }
        }),
    );
    put(
        "WakeSendResponse",
        json!({
            "type": "object",
            "required": ["ok", "sent", "error"],
            "properties": {
                "ok": { "type": "boolean" },
                "sent": { "type": "array", "items": schema_ref("WakeSentTarget") },
                "error": { "type": "string" }
            }
        }),
    );

    Value::Object(s)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn collect_refs(val: &Value, out: &mut Vec<String>) {
        match val {
            Value::Object(map) => {
                if let Some(Value::String(r)) = map.get("$ref") {
                    out.push(r.clone());
                }
                for v in map.values() {
                    collect_refs(v, out);
                }
            }
            Value::Array(arr) => {
                for v in arr {
                    collect_refs(v, out);
                }
            }
            _ => {}
        }
    }

    #[test]
    fn openapi_spec_is_valid_and_all_refs_resolve() {
        let spec = build_openapi_spec(Some("127.0.0.1:8787"));
        assert_eq!(spec.get("openapi").and_then(Value::as_str), Some("3.0.3"));

        let paths = spec.get("paths").and_then(Value::as_object).unwrap();
        assert!(paths.len() >= 80, "Thiếu route: chỉ có {}", paths.len());
        for path in paths.keys() {
            assert!(path.starts_with('/'), "Path không bắt đầu bằng /: {path}");
        }

        let schemas = spec
            .pointer("/components/schemas")
            .and_then(Value::as_object)
            .unwrap();
        let mut refs = Vec::new();
        collect_refs(&spec, &mut refs);
        assert!(!refs.is_empty());
        for r in refs {
            let name = r
                .strip_prefix("#/components/schemas/")
                .expect("Ref phải trỏ vào #/components/schemas/");
            assert!(schemas.contains_key(name), "Thiếu schema cho $ref: {r}");
        }
    }
}
