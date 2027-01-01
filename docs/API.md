# API của muop-agent Server

Tài liệu này mô tả toàn bộ REST API và sự kiện Socket.IO do Rust Server (`server/`) cung cấp. Viết tay theo mã nguồn ngày 2026-11-21; khi thêm hoặc đổi route/event, cập nhật file này.

- **Địa chỉ:** `http://<host>:8787` (server lắng nghe trên `0.0.0.0:8787`).
- **Định dạng:** JSON, khóa camelCase (`#[serde(rename_all = "camelCase")]`). Ngoại lệ: `GET /api/files/download` trả nội dung nhị phân.
- **Kích thước body:** tối đa 64MB (`MAX_REQUEST_BODY_BYTES`), đủ cho ảnh đính kèm base64.
- **Lỗi:** phần lớn endpoint trả `{"ok": false, "error": "<thông báo>"}` kèm HTTP 400, 404, 409, 403 hoặc 500 tùy trường hợp. Các endpoint đăng nhập và đọc code (LSP) trả HTTP 200 kèm `ok`/`error` để client hiển thị.
- **CORS:** cho phép mọi origin trong mạng LAN.
- **Nguồn khai báo:** route REST trong `server/src/api/mod.rs`; event Socket.IO trong `server/src/socket/mod.rs` và các module `*/socket.rs`, `setup/mod.rs`; DTO trong `server/src/models.rs`, `server/src/claude/questions.rs`.

## Mục lục

1. [Trạng thái, meta, quota](#1-trạng-thái-meta-quota)
2. [Session và lịch sử](#2-session-và-lịch-sử)
3. [Chat](#3-chat)
4. [Dự án](#4-dự-án)
5. [Git](#5-git)
6. [Kế hoạch (Plan)](#6-kế-hoạch-plan)
   - [Điều phối PM theo sự kiện](#6b-điều-phối-pm-theo-sự-kiện)
7. [Tương tác Claude Code](#7-tương-tác-claude-code)
8. [Câu hỏi AI (agy)](#8-câu-hỏi-ai-agy)
9. [Model theo conversation](#9-model-theo-conversation)
10. [File trên server](#10-file-trên-server)
11. [Đăng nhập agy](#11-đăng-nhập-agy)
12. [Đăng nhập Claude Code](#12-đăng-nhập-claude-code)
    - [Đăng nhập Codex](#12b-đăng-nhập-codex)
    - [Tài khoản sandbox Claude và Codex](#12c-tài-khoản-sandbox-claude-và-codex)
13. [Khởi tạo server (setup)](#13-khởi-tạo-server-setup)
    - [Cài đặt hệ thống máy chủ (system-toggles)](#13b-cài-đặt-hệ-thống-máy-chủ-system-toggles)
14. [Máy SSH](#14-máy-ssh)
15. [Language server và mã nguồn](#15-language-server-và-mã-nguồn)
16. [Docker qua SSH](#16-docker-qua-ssh)
17. [Socket.IO](#17-socketio)
26. [Cập nhật OTA (`/api/update/*` & `release-*` CLI)](#26-cập-nhật-ota-apiupdate--release--cli)
27. [Thùng rác](#27-thùng-rác)

---

## 1. Trạng thái, meta, quota

### `GET /api/sessions`

`{ "sessions": [SessionSummary] }`: tóm tắt mọi conversation (không kèm steps, files, lanes). Tối đa 500. Mỗi mục Claude/Codex sandbox có `cliAccountId` (`sb-...`). Trường này được bỏ qua với Main và các provider khác. agy dùng `agyAccountId`.

### `GET /api/meta`

`MetaPayload`: `projects`, `availableModels`, `agySandboxModels` (`[{accountId, label, modelIds}]`: model agy của từng tài khoản sandbox đang đăng nhập, lấy qua `agy acp` của đúng tài khoản; rỗng nếu chưa có), `effortLevels`, `modelLabels`, `modelContextLimits`, `hostname`, `lanIps`, `port`, `timestamp`. Khi chưa sẵn sàng trả `{ "error": "meta không sẵn sàng" }`.

REST trả thêm `claudeSandboxModels` và `codexSandboxModels`. Mỗi trường là mảng `[{ accountId, label, modelIds, modelLabels }]`, rỗng khi chưa có model trong cache. `label` là nhãn tài khoản, `modelIds` chứa id model gốc và `modelLabels` ánh xạ id gốc sang tên hiển thị. Khi gửi model sandbox, ghép `@<accountId>` vào id sau hậu tố mức. Dùng REST để lấy hai mảng này. Payload `meta:update` hiện chưa chứa hai trường đó.

`effortLevels` là các mức suy nghĩ CLI `claude` hỗ trợ, đọc từ `claude --help` (ví dụ `low, medium, high, xhigh, max`). Model Claude được phát dạng `claude-cli:<model>-<mức>`; khi chạy server tách hậu tố và truyền `--effort <mức>`. Rỗng nếu không đọc được CLI.

### `GET /api/streams`

`{ "activeStreams": { <conversationId>: ChatTurnStreamState } }`: các lượt chat đang chạy.

### `GET /ping`, `GET /health`, `GET /api/ping`

Kiểm tra server sống:

```json
{
  "status": "ok",
  "app": "muop-agent-rust-server",
  "engine": "rust-axum-socketio",
  "serverVersion": "1.1.22-22",
  "hostname": "...",
  "ips": ["192.168.x.x"],
  "port": 8787,
  "timestamp": "2026-11-21T10:00:00+07:00"
}
```

### `GET /api/quota`

`QuotaSnapshot` có dạng `{ "agy": QuotaReport, "claude": QuotaReport, "codex": QuotaReport }` và chứa quota Main của ba provider. Các route quota đọc dữ liệu đã lưu. Watcher, lượt chat và thông báo từ CLI cập nhật dữ liệu nền.

`QuotaReport` có dạng `{ "provider": "agy" | "claude" | "codex", "groups": [ModelQuotaGroup], "error": "" }`. `ModelQuotaGroup` gồm `{ displayName, description, buckets: [ModelQuotaBucket] }`. `ModelQuotaBucket` gồm `{ bucketId, displayName, description, window, remainingFraction, remainingPercent, resetTime }`. Khi thiếu dữ liệu, `groups` rỗng và `error` ghi lý do.

### `GET /api/quota/agy`

Đọc quota Antigravity đã lưu từ hub. Query tùy chọn `accountId` chọn tài khoản như mục 11.1.

### `GET /api/quota/claude`

Đọc quota Claude đã lưu từ kênh control `get_usage` và sự kiện rate limit. Query `accountId` thiếu, rỗng hoặc `main` chọn Main. Mã `sb-...` chọn tài khoản Claude sandbox. Mã sai định dạng hoặc tài khoản không tồn tại trả HTTP 200, `groups: []` và `error` tiếng Việt.

### `GET /api/quota/codex`

Đọc quota Codex đã lưu từ `account/rateLimits/read` hoặc `account/rateLimits/updated`. Query `accountId` là tùy chọn. Quy tắc chọn tài khoản và báo lỗi giống route Claude. Nhóm `Codex (<gói>)` có các bucket `five_hour` (cửa sổ ≤ 6 giờ, `window: "5h"`) và `seven_day` (cửa sổ ≥ 7 ngày, `window: "weekly"`) khi có dữ liệu. `remainingPercent` = 100 − `usedPercent`. `resetTime` dùng RFC 3339 và có thể rỗng.

### `GET /api/quota/overview`

Trả tổng quan quota (5h và tuần nếu có) của tất cả CLI (`Antigravity`, `Claude Code`, `Codex`) và mọi tài khoản Main/Sandbox đang quản lý. Đọc nhanh từ DB/RAM trong `spawn_blocking`, không chạy subprocess CLI.

Query tùy chọn:
- `refresh`: boolean (`?refresh=true` xóa bộ nhớ đệm đọc quota của Main và các tài khoản Antigravity sandbox trước khi đọc lại).

Response `QuotaOverviewResponse` (mọi trường đều dùng `camelCase`):

```json
{
  "items": [
    {
      "id": "claude:main",
      "provider": "claude",
      "cliName": "Claude Code",
      "environment": "Main",
      "accountId": "",
      "accountLabel": "",
      "account": "dev@example.com",
      "plan": "pro",
      "loggedIn": true,
      "enabled": true,
      "groups": [
        {
          "displayName": "Claude Code (pro)",
          "description": "...",
          "buckets": [
            {
              "bucketId": "five_hour",
              "displayName": "Phiên 5 giờ",
              "description": "...",
              "window": "5h",
              "remainingFraction": 0.8,
              "remainingPercent": 80.0,
              "resetTime": "2026-12-31T05:00:00Z"
            },
            {
              "bucketId": "seven_day",
              "displayName": "Tuần",
              "description": "...",
              "window": "weekly",
              "remainingFraction": 0.55,
              "remainingPercent": 55.0,
              "resetTime": "2027-01-05T00:00:00Z"
            }
          ]
        }
      ],
      "error": "",
      "verificationUrl": ""
    }
  ]
}
```

Các trường của `CliQuotaOverviewItem`:
- `id`: `"<provider>:main"` với tài khoản chính, `"<provider>:<accountId>"` với tài khoản sandbox.
- `provider`: `"agy"` | `"claude"` | `"codex"`.
- `cliName`: `"Antigravity"` | `"Claude Code"` | `"Codex"`.
- `environment`: `"Main"` | `"Sandbox"`.
- `accountId`: rỗng với Main; mã `"sb-..."` với Sandbox.
- `accountLabel`: rỗng với Main; nhãn người dùng đặt với Sandbox.
- `account`: email hoặc định danh tài khoản (có thể rỗng).
- `plan`: gói tài khoản (có thể rỗng).
- `loggedIn`: boolean. Với Antigravity, suy ra `true` khi có `account` hoặc có ít nhất một nhóm quota.
- `enabled`: boolean (tài khoản Antigravity sandbox có thể `false`; Main và Claude/Codex sandbox luôn `true`).
- `groups`: mảng `ModelQuotaGroup` như `GET /api/quota`.
- `error`: lý do lỗi tiếng Việt khi không đọc được quota (rỗng khi bình thường).
- `verificationUrl`: URL xác minh tài khoản Google khi Antigravity yêu cầu xác minh (rỗng nếu không cần).

---

## 2. Session và lịch sử

### `GET /api/session?id=<sessionId>`

Alias: `GET /api/session/detail?id=<sessionId>`.

Trả `ConversationSession`: `id`, `title`, `createdAt`, `updatedAt`, `status`, `currentPhase`, `steps` (tối đa 100 bước gần nhất), `subagentLanes`, `lanesLoaded`, `filesTouched`, `selectedModel`, `contextTokens`, `contextModel`, và các trường khác. Thiếu `id` trả 400 (`{"error": "Missing session id"}`), không tìm thấy trả 404.

Chi tiết session Claude/Codex sandbox có thêm `cliAccountId`, cùng quy ước với `GET /api/sessions`. Route context ở mục này định tuyến theo session và tài khoản đã gắn.

Lượt đang chạy được lấy từ stream hiện tại, nên trạng thái `running` đúng khi mở conversation.

### `GET /api/session/steps?id=<sessionId>&before_step=<index>&before_at=<createdAt>&limit=<n>`

Phân trang lịch sử. Lấy `limit` bước (mặc định 50) nằm ngay trước `before_step`. Alias tham số: `beforeStep`, `before_step_index`.

- Conversation **thường**: dùng `before_step` (chỉ số bước), `before_at` bị bỏ qua.
- Conversation thuộc **chuỗi nhiều thành viên** (`conversation_threads`, id root hoặc thành viên đều được): dùng `before_at` (ISO 8601, mốc thời gian của bước cũ nhất đang có; RFC 3339 hoặc `YYYY-MM-DDTHH:MM:SS[.f]` coi là UTC). Không có `before_at` thì trả trang mới nhất. `before_step` bị bỏ qua vì chỉ số bước của các thành viên nằm trong các transcript khác nhau. Trả các bước của **mọi thành viên** gộp theo thời gian; bước cùng mốc thời gian nằm ngọn trang không bị cắt đôi. `totalSteps` là tổng của mọi thành viên.

Trả `SessionStepsPageResponse`:

```json
{
  "sessionId": "...",
  "steps": [AgentStep],
  "hasMore": true,
  "earliestStepIndex": 1200,
  "totalSteps": 2560
}
```

Thiếu `id` trả 400, không tìm thấy trả 404.

### `GET /api/session/share?id=<sessionId>&from_step=<index>&page=<n>&limit=<n>`

Lịch sử chia sẻ, đi **tiến** từ `from_step` (mặc định 0) tới tin mới nhất. Trang `page` (đếm từ 0, mặc định 0) gồm các bước có `step_index` trong `[from_step + page*limit, from_step + (page+1)*limit)`, tăng dần theo thời gian. `limit` mặc định 50, tối đa 100. Chia theo khoảng `step_index` (không theo số lượng) vì `step_index` của agy có thể thưa; trang có thể có ít hơn `limit` bước. Alias: `fromStep`. Trang vượt `totalPages` trả `steps` rỗng. Thiếu `id` trả 400, không tìm thấy trả 404.

```json
{
  "sessionId": "...",
  "fromStep": 120,
  "page": 0,
  "pageSize": 50,
  "totalPages": 20,
  "lastStepIndex": 1083,
  "totalSteps": 1064,
  "hasMore": true,
  "steps": [AgentStep]
}
```

App dùng link này cho nút chia sẻ trên mỗi đoạn chat: gửi prompt kèm link vào conversation có sẵn hoặc mới (cùng project) để agent tự đọc lại từng trang.

### `GET /api/session/context?id=<sessionId>[&refresh=true]`

Phân rã cửa sổ ngữ cảnh của conversation (giống lệnh `/context`): tổng token, giới hạn và token của từng thành phần. Với chuỗi bàn giao, đo thành viên đang hoạt động. Thiếu `id` trả 400; lỗi nghiệp vụ (không tìm thấy, CLI lỗi, chưa có số liệu) trả HTTP 200 với `ok: false` và `error` tiếng Việt. Kết quả được nhớ 120 giây theo (conversation, `updatedAt`, model); `refresh=true` bỏ qua bộ nhớ đệm.

- **Claude (`provider: "claude-cli"`, `estimated: false`)**: server nạp lại conversation bằng `claude --resume` rồi gửi control request `get_context_usage` (cùng giao thức SDK của extension). Không gọi model, không ghi transcript, mất ~2 giây. `categories` là các nhóm của CLI (`System prompt`, `System tools`, `MCP server instructions`, `Memory files`, `Skills`, `Messages`, `Autocompact buffer`, `Free space`...), `kind` là `used` (tính vào `totalTokens`), `deferred` (chưa nạp, không tính), `buffer` hoặc `free`. `messages` tách phần tin nhắn (người dùng, phản hồi, lệnh gọi tool, kết quả tool, tệp đính kèm/nhắc nhở hệ thống, chưa phân loại, theo từng tool). `sections` liệt kê file bộ nhớ, tool MCP (kèm cờ `deferred`), skill, slash command.
- **agy (`provider: "agy"`)**: ưu tiên lấy `tokenBreakdown` + `promptSections` của lượt gần nhất qua hub (`GetCascadeTrajectoryGeneratorMetadata`, `estimated: false`), kết hợp `transcript.jsonl` để tách: từng file quy tắc trong `<user_rules>` (`<RULE[path]>`, chia tỉ lệ theo ký tự), từng skill trong `<skills>`, từng MCP server trong `<mcp_servers>`, danh sách tool hệ thống (`Tools.children`) và từng tệp đã đọc qua `read_file`/`view_file` (`group: "file"`, số token thật từng bước). Khi hub không chạy hoặc phản hồi cũ không có `tokenBreakdown`, chuyển sang ước tính dự phòng (`estimated: true`) từ file hướng dẫn trên đĩa (`AGENTS.md`, `.agents/rules/*.md`, `~/.gemini/GEMINI.md`) và các bước đang tải.
- **Codex (`provider: "codex"`, `estimated: true`)**: Codex không có API phân rã, nên `totalTokens` là số đo thật (`token_count.last_token_usage.input_tokens`); server đọc file rollout JSONL đầy đủ (`$CODEX_HOME/sessions/.../rollout-*.jsonl`, tính từ mốc `compacted` gần nhất nếu có) để tách `base_instructions`/developer prompt, từng file `AGENTS.md`/`AGENTS.override.md`, danh sách và nội dung `<skill>`, đính kèm hệ thống, tin nhắn, lệnh gọi tool, toàn văn kết quả tool và tệp đã đọc (`group: "file"`), ước tính ≈ 4 byte UTF-8/token và khớp về đúng `totalTokens`. Khi không tìm thấy file rollout, chuyển sang ước tính dự phòng từ file hướng dẫn trên đĩa và các bước đang tải.

```json
{
  "ok": true, "error": "", "conversationId": "...", "provider": "claude-cli",
  "model": "claude-haiku-5-5", "estimated": false, "sourceNote": "...",
  "totalTokens": 202550, "maxTokens": 1000000, "percentage": 20.255,
  "autoCompactThreshold": 967000,
  "categories": [{"id": "system_prompt", "name": "System prompt", "tokens": 3703, "kind": "used"}],
  "messages": {"userTokens": 15, "assistantTokens": 2006, "thinkingTokens": 0, "toolCallTokens": 521,
               "toolResultTokens": 7263, "attachmentTokens": 102602, "otherTokens": 76494,
               "tools": [{"name": "Bash", "callTokens": 521, "resultTokens": 7263}], "attachments": []},
  "sections": [{"id": "skills", "title": "Skills", "totalTokens": 6530,
                "items": [{"name": "loop", "detail": "built-in", "tokens": 115, "deferred": false}]}],
  "fetchedAt": "2026-12-24T00:00:00Z"
}
```


**`sources` và `hints` (Claude, agy và Codex)**: `sources` liệt kê token theo từng file hoặc thành phần (file hướng dẫn như AGENTS.md/CLAUDE.md/GEMINI.md, file bộ nhớ, skill, MCP server, tool, system prompt, tệp đã đọc trong hội thoại...), sắp giảm dần theo `tokens`. Mục có `tokens` = 0 không được liệt kê. `hints` là gợi ý tối ưu tiếng Việt cho các file hướng dẫn/bộ nhớ lớn, tối đa 5, cảnh báo (`warn`) đứng trước. Mỗi `ContextSource` có:

| Trường | Ý nghĩa |
| :--- | :--- |
| `id` | Khóa ổn định, ví dụ `instruction:<đường dẫn>`, `memory:<đường dẫn>`, `skill:<tên>`, `file:<đường dẫn>`, `instructions_rendered`. |
| `group` | `instructions` (file hướng dẫn project), `memory`, `skill`, `mcp`, `system`, `attachment`, `message`, `file` (tệp đã đọc trong hội thoại). |
| `label` | Tên hiển thị, ví dụ `AGENTS.md`, `MEMORY.md`. |
| `path` | Đường dẫn file; rỗng nếu không phải file. |
| `bytes` | Số byte UTF-8 của file (lấy từ transcript); 0 nếu không biết. |
| `tokens` | Số token ước tính (hoặc đo được) của nguồn. |
| `percent` | `tokens * 100 / totalTokens`, giá trị thô (số thực, app tự làm tròn khi hiển thị); 0 nếu `deferred` hoặc `totalTokens` = 0. |
| `estimated` | `true` nếu token được chia theo tỉ lệ ký tự hoặc là phần CLI không phân loại được. |
| `deferred` | `true` nếu nguồn chưa nạp vào context (tool MCP trì hoãn). Không cộng vào phần đang dùng, `percent` luôn 0. |
| `note` | Chú thích ngắn (loại memory, nguồn skill, lý do ước tính...). |

Mỗi `ContextHint` có `severity` (`warn` khi nguồn ≥ 10% cửa sổ, `info` khi ≥ 3%), `sourceId` (trỏ tới `ContextSource.id`), `title` và `detail`. Chỉ nguồn thuộc nhóm `instructions` và `memory` mới sinh gợi ý.

Cách tính token: CLI chỉ báo một số gộp cho attachment `instructions`. Server đọc tối đa 400 dòng hoặc 4 MB đầu transcript để tìm attachment này, lấy độ dài từng file (không giữ nội dung) rồi chia số token gộp theo tỉ lệ số ký tự. Vì vậy kết quả là ƯỚC TÍNH theo từng file, tổng vẫn khớp với số CLI đếm.

Nguồn `instructions_rendered` xuất hiện khi CLI đếm thêm một bản render của chính nội dung attachment `instructions`. Khi đó API tính khoảng 2 bản của cùng nội dung. Đã đo: conversation `hi` trong project muop-agent khoảng 203K token, trong khi thư mục rỗng chỉ khoảng 22,6K token. Phần chênh lệch đến từ attachment hướng dẫn (nội dung các file) và bản render của nó. Nếu các file không đổi, mỗi lượt vẫn tốn khoảng đó.

Ví dụ `sources` và `hints` (cắt bớt, số liệu minh họa theo AGENTS.md của project):

```json
{
  "totalTokens": 203268,
  "sources": [
    {"id": "instruction:/home/u/proj/AGENTS.md", "group": "instructions", "label": "AGENTS.md",
     "path": "/home/u/proj/AGENTS.md", "bytes": 387147, "tokens": 84498, "percent": 41.57,
     "estimated": true, "deferred": false,
     "note": "Ước tính theo tỉ lệ số ký tự trong attachment hướng dẫn project."},
    {"id": "instructions_rendered", "group": "instructions",
     "label": "Bản render của hướng dẫn project (CLI đếm trùng nội dung)", "path": "", "bytes": 0,
     "tokens": 80816, "percent": 39.76, "estimated": true, "deferred": false,
     "note": "Có vẻ cùng nội dung với các file hướng dẫn ở trên; API thật cũng tính khoảng này nên mỗi lượt vẫn tốn token."}
  ],
  "hints": [
    {"severity": "warn", "sourceId": "instruction:/home/u/proj/AGENTS.md",
     "title": "Tổng token liên quan đến AGENTS.md ≈ 165K (81% cửa sổ)",
     "detail": "Gồm nội dung các file hướng dẫn và bản render mà CLI đếm thêm; cả hai đều được nạp mỗi lượt. Rút gọn file lớn nhất sẽ giảm cả hai phần."},
    {"severity": "warn", "sourceId": "instruction:/home/u/proj/AGENTS.md",
     "title": "AGENTS.md chiếm 42% cửa sổ ngữ cảnh",
     "detail": "378 KB ≈ 84K token và được nạp MỖI lượt. Gợi ý: rút gọn, tách phần chi tiết sang docs/ và chỉ giữ mục lục trong file này."}
  ]
}
```

Lưu ý khi đọc ví dụ: `hints` gộp `AGENTS.md` và `instructions_rendered` thành một cảnh báo tổng (165K ≈ 81%), nên tổng các `percent` của `sources` có thể vượt 100% khi cộng các nguồn trùng nội dung. Đây là chủ đích để phản ánh đúng số token thật mỗi lượt.

---

## 3. Chat

### `POST /api/chat/send`

Gửi một prompt tới agent. Body `ChatSendRequest`:

| Trường | Kiểu | Ghi chú |
| :--- | :--- | :--- |
| `prompt` | string | Nội dung. Bắt đầu bằng `/plan` để chạy claude-cli ở plan mode. |
| `projectPath` | string | Thư mục làm việc. |
| `conversationId` | string | Để trống để tạo conversation mới. |
| `agentName` | string | Ví dụ `Coordinator`. |
| `model` | string | `claude-cli:<model-id>`, `codex:<model>-<mức>` hoặc `agy:<model>`. Hậu tố `@<accountId>` chỉ định sandbox. |
| `images` | array | Đính kèm (ảnh và tệp bất kỳ): `[{ "name", "mimeType", "dataBase64" }]`. Tối đa 10 đính kèm mỗi tin, trong đó tối đa 6 ảnh; mỗi ảnh và mỗi tệp tối đa 20MB (ảnh tính trước khi thu nhỏ). Server phân loại theo NỘI DUNG THẬT (PNG/JPEG/WebP là ảnh, mọi thứ khác là tệp), không tin `mimeType`. Vượt giới hạn: HTTP 400 với lỗi tiếng Việt, không lưu gì. Tin chỉ có tệp mà không có chữ dùng câu mặc định "Hãy đọc các tệp đính kèm.". |
| `agyAccountId` | string \| null | Tài khoản agy sandbox (`sb-...`) cho conversation MỚI của provider agy. Rỗng/thiếu = Main. Conversation đã có thì dùng tài khoản đã gắn; xem mục 11.1. |
| `pmMode` | boolean | Tùy chọn. `true` bật PM Mode cho conversation: prompt có khối `<muop-pm-context>` và server lưu `enabled` cho conversation (chat mới: gắn vào conversation vừa tạo nên app bật PM ngay từ lượt đầu bằng nút PM ở khung chat mới). Thiếu/`false` giữ trạng thái đã lưu của conversation. |
| `cliAccountId` | string \| null | Trường bổ sung của REST để chọn tài khoản Claude/Codex (`sb-...` hoặc `main`). Khi gửi vào conversation hiện có, đổi tài khoản có thể định tuyến qua bàn giao (mục 23). |
| `clientMessageId` | string | Mã do app cấp, MỖI ý định gửi một mã (nút gửi, Enter và thử lại cùng một ý định dùng chung mã; hai tin giống hệt do người dùng chủ động gửi có hai mã khác nhau). Server đăng ký mã trước khi chạy provider: gửi lại cùng mã và cùng nội dung trả kết quả cũ, không chạy lượt thứ hai; cùng mã khác nội dung trả lỗi `clientMessageConflict`. Khóa giữ 7 ngày. |

Phản hồi (dùng chung cho `POST /api/chat/send`, ack của socket `chat:send` và `GET /api/chat/message-status`):

```json
{ "ok": true, "clientMessageId": "…", "conversationId": "…", "rootId": "…", "projectPath": "…",
  "source": "claude-cli", "delivery": "", "status": "accepted",
  "error": "", "errorCode": "", "retryable": false }
```

- `status`: `accepted` (server đã nhận tin; `conversationId` có thể còn rỗng với tin đầu), `pending` / `unknown` (chưa rõ kết quả, chỉ được tra cứu bằng `GET /api/chat/message-status`, KHÔNG gửi lại), `failed` (chắc chắn chưa chạy provider, được gửi lại cùng mã).
- `rootId`: conversation gốc dùng để vào room (mục 17.5); khác `conversationId` khi tin thuộc chuỗi bàn giao hoặc conversation con.
- `retryable`: `true` khi `failed` và gửi lại cùng mã là hợp lệ; `false` với `clientMessageConflict` (phải dùng mã mới). `errorCode` hiện có `clientMessageConflict` và `pmLocked`, còn lại rỗng.
- HTTP 200 khi `ok`, 400 khi `failed` (kể cả xung đột mã). Trạng thái `pending`/`unknown` không bị chuyển thành `failed`.
- **Không còn khóa tin nhắn khi kế hoạch PM đang chạy (đổi 2026-12-31)**: tin người dùng gửi bình thường ở mọi trạng thái kế hoạch, kể cả `approved`/`executing`/`verifying`/`needs_fix`; server không còn trả `pmLocked` (client cũ vẫn xử lý được mã này). `lock` của `GET /api/delegation/pm-mode` còn nguyên và chỉ để client khóa đúng ba điều khiển ở khung chat: nút bật/tắt PM Mode, chọn model, chọn mức suy nghĩ (server KHÔNG kiểm tra việc đổi model/PM giữa chừng, đây là khóa ở giao diện). Đổi điều phối viên và hủy kế hoạch vẫn đi qua endpoint riêng.
- `delivery`: `steer`, `followUp` hoặc rỗng (mục 8.16 của AGENTS.md). Với `steer` không có bước người dùng riêng được đảm bảo.

Lượt chat chạy bất đồng bộ. Tiến độ (`conversation:stream`) và bước thật (`conversation:update`) chỉ phát vào room `conversation:<rootId>` của socket đã `conversation:watch` (mục 17.5); `chat:stream`, `session:update`, `streams:update` và `fileschange` không còn phát chung. Phản hồi gửi KHÔNG tự tạo bong bóng lịch sử: bước người dùng thật đến qua `conversation:update` và mang `clientMessageId` (server gắn theo sổ gửi, khớp nội dung và thời điểm; không gắn khi không chắc chắn).

Ảnh được server nhận diện định dạng từ nội dung (PNG/JPEG/WebP), thu nhỏ cạnh dài về 1568px, lưu vào `~/.local/share/muop-agent/uploads/`. Claude CLI nhận ảnh qua `stream-json`; agy nhận prompt có khối `[Ảnh đính kèm]` liệt kê đường dẫn file.

**Tệp không phải ảnh** (PDF, txt, zip...) đi chung trường `images`. Server lưu vào `~/.local/share/muop-agent/uploads/files/<id duy nhất>/<tên đã làm sạch>` trên máy chạy lượt (quyền `0600`, không bit thực thi, không ghi đè; tên bỏ đường dẫn, `..`, ký tự điều khiển và `/ \ : * ? " < > |`, tối đa 120 ký tự, tên rỗng thành `tep-<n>`). Mọi provider (Claude, agy qua hub và ACP, Codex) nhận thêm khối cuối prompt, mỗi dòng một tệp, để agent đọc bằng tool đọc file:

```
[Tệp đính kèm]
- <tên gốc> (<kích thước>) -> <đường dẫn tuyệt đối>
Hãy đọc các tệp trên bằng công cụ đọc file trước khi trả lời.
```


Trong lịch sử, bước `USER_INPUT` KHÔNG hiện khối này: nội dung đã gỡ khối và `steps[].fileNames` là danh sách tên gốc các tệp đính kèm (bỏ trống khi không có). Tệp chỉ có tên, không có URL tải về (`imageUrls` chỉ cho ảnh). Delta/bàn giao giữa các máy ghi `[kèm N tệp]` thay cho khối thô.

Nếu lượt lỗi khớp mẫu rate limit, server tự xếp lịch gửi lại (xem `retry:update`).

### `GET /api/chat/message-status`

Tra cứu kết quả gửi theo mã, chỉ đọc, không chạy gì. Query: `clientMessageId=<mã>` và tùy chọn `wait=<ms>` (tối đa 10000): khi lượt còn `pending` hoặc đã `accepted` nhưng chưa có `conversationId`, server chờ một lần (đánh thức khi bản ghi đổi, không có vòng hỏi lặp). Dùng khi mất phản hồi gửi, khi kết nối lại, mở lại app hoặc người dùng bấm "Kiểm tra lại". Phản hồi như phản hồi gửi kèm `found` (`true` khi server có ghi nhận mã), `createdAt`, `updatedAt`. Mã không có trong sổ: `{ ok: true, found: false, status: "unknown" }` (HTTP 200). Thiếu mã: 400. Không đọc được sổ: `{ ok: false, errorCode: "statusUnavailable", status: "unknown" }`.

Không có `clientMessageId` mà có `conversationId=<id>` thì trả danh sách mã đã gửi vào conversation đó: `{ ok, conversationId, messages: [{ clientMessageId, status, delivery, promptDigest (sha256 của nội dung đã cắt khoảng trắng), createdAt, updatedAt, inThisProcess }] }`.

### `POST /api/chat/stop`

Body: `{ "conversationId": "..." }`. Dừng lượt đang chạy của conversation. Phản hồi: `{ "ok": true, "stopped": <bool> }`.

### `GET /api/settings/permission?provider=<claude|agy|codex>[&accountId=<id>][&conversationId=<id>]`, `POST /api/settings/permission`

Quyền `ask`/`full` của provider. Body POST: `{ "provider", "mode": "ask"|"full", "accountId"?, "conversationId"? }` (hai trường tùy chọn; body cũ chỉ có `provider` và `mode` vẫn chạy). Với `agy`, quyền là preset toàn cục của hub **của tài khoản được chọn**:

- `conversationId` đã gắn tài khoản sandbox thì dùng tài khoản đó, ưu tiên hơn `accountId`. Conversation chưa gắn (kể cả `new`) dùng `accountId`.
- `accountId` rỗng hoặc `main` là Main (hành vi cũ).
- Phản hồi `agy` có thêm `accountId` (khóa tài khoản: `main` hoặc `sb-...`). Đã đối chiếu với `handle_permission_mode_get` (`api/chat.rs`); route thật là `/api/settings/permission`, không có `/api/permission-mode`. Daemon bản cũ chưa trả trường này (chưa kiểm chứng trên bản mới).
- Sandbox thiếu hub (chưa có token trong keyring hoặc hub không chạy): `{ "ok": false, "error": "Tài khoản sandbox <nhãn> chưa có hub (cần đăng nhập lại để ghi token vào keyring)" }`. Không rơi về Main.
- Id sai định dạng hoặc sandbox không tồn tại: `ok: false` với lỗi tiếng Việt.

Với `claude` (alias `claude-cli`) và `codex`, liên kết sandbox của `conversationId` được ưu tiên trước `accountId`. Khi chưa có liên kết, `accountId` thiếu, rỗng hoặc `main` chọn Main. GET và POST thành công trả `accountId` đã chọn (`""` cho Main). `mode` dùng chung theo provider, nên POST đổi chế độ của cả Main và các sandbox cùng provider. Mã sandbox sai hoặc tài khoản không tồn tại trả `ok: false`.

Lỗi nghiệp vụ trả HTTP 200 với `ok: false`. Steer và hủy lượt agy đi qua hub của tài khoản gắn với conversation, không đổi API.

### `GET /api/chat/attachment`

Dùng URL tương đối trong `steps[].imageUrls` để tải ảnh tin người dùng hoặc ảnh từ kết quả công cụ.

- `?path=<file>` đọc ảnh PNG, JPEG hoặc WebP trên máy chủ.
- `?cid=<sessionId>&codex=<key>&i=<n>` đọc ảnh nhúng trong lịch sử Codex theo khóa và chỉ số máy chủ cung cấp.
- Claude: `?cid=<sessionId>&uuid=<uuid dòng user>&i=<n>`, server đọc lại block base64 từ transcript.

Trả nội dung ảnh. Lỗi trả JSON `{ "ok": false, "error" }` với 404 hoặc 500.

### `POST /api/chat/retry/cancel`

Hủy lịch tự gửi lại sau rate limit. Body: `{ "conversationId": "..." }`. Phản hồi: `{ "ok": true, "cancelled": <bool>, "conversationId" }`. Thiếu `conversationId` trả 400.

### `POST /api/chat/schedule`

Hẹn giờ gửi một tin nhắn vào conversation. Body: `{ "conversationId", "projectPath", "model", "agentName", "prompt", "delaySeconds" }`. `delaySeconds` tính từ đồng hồ server, phải từ 1 đến 604800 (7 ngày). `conversationId` và `prompt` không được rỗng; `prompt` tối đa 8000 ký tự. Phản hồi `200` `{ "ok": true, "scheduled": ScheduledSendDto }` với `ScheduledSendDto` = `{ id, conversationId, projectPath, model, agentName, prompt, runAt (RFC3339 UTC), createdAt }`. Lỗi `400` `{ "ok": false, "error" }`. Gửi `delaySeconds: 0` không đi qua đây (app gửi thường).

Lịch lưu trong SQLite nên còn sau khi server khởi động lại; lịch quá giờ khi server khởi động thì gửi ngay. Khi conversation đang có lượt chạy, lịch chờ và thử lại sau 10 giây.

### `POST /api/chat/schedule/cancel`

Hủy lịch hẹn giờ. Body: `{ "id" }`. Phản hồi `{ "ok": true, "cancelled": <bool>, "id" }`. `cancelled: false` khi lịch đã gửi hoặc đã hủy. Thiếu `id` trả 400.

### `POST /api/chat/retry/confirm`

Hẹn gửi lại lượt bị giới hạn đang chờ quyết định (xem `retry:decision:update`). Body: `{ "conversationId", "autoRetry" }`. `autoRetry: true` bật auto retry (`enabled`) cho conversation này để các lần sau tự hẹn giờ không cần hỏi. Phản hồi `200` `{ "ok": true, "conversationId", "autoRetry" }`; `409` `{ "ok": false, "error" }` khi không còn quyết định nào (đã xử lý hoặc không có). Sau khi xác nhận, lịch gửi lại đi theo `retry:update` như bình thường.

### `POST /api/chat/retry/dismiss`

Bỏ qua quyết định chờ xác nhận. Body: `{ "conversationId" }`. Phản hồi `{ "ok": true, "dismissed": <bool>, "conversationId" }`.

### `POST /api/chat/retry/send-now`

Gửi ngay lịch tự gửi lại đang chờ, không đợi hết giờ. Body: `{ "conversationId": "..." }`. Lượt được chạy nền, kết quả đi qua `conversation:update` của room và `retry:update` như lượt thường (lịch biến mất khỏi `retry:update` ngay khi gửi). Phản hồi:

- `200` `{ "ok": true, "sent": true, "conversationId" }`.
- `409` `{ "ok": false, "sent": false, "error" }` khi không có lịch nào đang chờ (chưa có, hoặc đang đọc quota để tính giờ).
- `400` khi thiếu `conversationId`.

### `GET /api/chat/retry/config?id=<conversationId>`

Cấu hình tự gửi lại của một conversation. Chưa đặt thì trả mặc định. Phản hồi: `{ "ok": true, "config": RetryConfigDto }` với `RetryConfigDto` = `{ conversationId, enabled (false: hỏi trước khi gửi lại; true: auto retry), prompt (""), maxAttempts (8), intervalMinutes (5), useQuotaReset (true) }`.

- `prompt` rỗng: gửi lại đúng nội dung của lượt bị giới hạn.
- `useQuotaReset`: chờ đến mốc reset muộn nhất của quota đã hết; không có thì dùng `message` (thời gian CLI báo) rồi tới `intervalMinutes`.

### `POST /api/chat/retry/config`

Body: `RetryConfigDto` (đủ các trường như trên). Lưu và áp dụng ngay cho lịch đang chờ (tắt thì hủy lịch). Phản hồi `{ "ok": true, "config" }`. Lỗi 400 khi `maxAttempts` > 20, `intervalMinutes` ngoài 1..720, `prompt` dài hơn 4000 ký tự, hoặc thiếu `conversationId`.

---

## 4. Dự án

### `POST /api/project/create`

Body `CreateProjectRequest`: `{ "name", "template": "standard", "description" }`. Tạo thư mục project mới theo template. Phản hồi `CreateProjectResponse`: `{ "ok", "message", "project", "error" }`; lỗi trả 400.

### `GET /api/project/agents?path=<projectPath>`

Alias: `?name=<projectName>`. Phản hồi `ProjectAgentsResponse`: `{ "ok", "projectPath", "projectName", "availableAgents", "customAgents", "skills", "rules", "error" }`.

### `GET /api/claude/extensions?path=<projectPath>[&accountId=<id>]`

Phản hồi `{ "ok", "items": [CustomAgentSpec] }` gồm skill, agent và command. Ưu tiên `<projectPath>/.claude` rồi đến `.claude` trong HOME của tài khoản đã chọn. `accountId` thiếu, rỗng hoặc `main` dùng HOME Main. Mã sai định dạng trả 400, tài khoản không tồn tại trả 404, lỗi đọc hoặc quét trả 500 với `{ ok: false, items: [], error }`.

---

## 5. Git

### `GET /api/git/history?projectPath=<path>&branch=<name>&limit=<n>`

Lịch sử commit. `limit` mặc định 100, tối đa 500. Phản hồi `GitHistoryResponse`: `{ ok, projectPath, projectName, currentBranch, branches, totalCommits, commits: [GitCommitSummary], error }`.

### `GET /api/git/status?projectPath=<path>`

Trạng thái git của project so với HEAD, dùng để tô màu explorer:

```json
{ "ok": true, "isRepo": true, "kinds": { "/abs/path/file.dart": "modified", "/abs/path/new.dart": "created" }, "truncated": false, "error": "" }
```

- `isRepo = false` nếu thư mục không nằm trong git repository; khi đó client dựa vào thay đổi do agent ghi.
- `kinds`: `created` (file mới hoặc chưa được theo dõi), `modified`, `deleted`. Tối đa 5000 mục; `truncated = true` nếu bị cắt.

### `GET /api/git/commit?projectPath=<path>&hash=<hash>`

Chi tiết một commit (`GitCommitDetailResponse`, kèm danh sách `GitCommitFileChange`: `path`, `status`, `additions`, `deletions`). `hash` phải là hex từ 4 đến 40 ký tự, không thì 400.

### `POST /api/git/push`

Body `GitPushRequest`: `{ "projectPath", "branch" }`. Chạy `git push` cho branch đã chọn. Phản hồi `GitPushResponse`: `{ ok, message, output, error }`.

---

## 6. Kế hoạch (Plan)

### `GET /api/plan/pending?id=<conversationId>`

Alias: `conversationId`. Trả `{ "ok": true, "plans": [PlanArtifactInfo] }` (`fileName`, `filePath`, `title`, `summary`, `updatedAt`, `requestFeedback`, `content`). Thiếu id trả 400.

### `POST /api/plan/action`

Body `PlanActionRequest`:

| Trường | Ghi chú |
| :--- | :--- |
| `conversationId` | Conversation chứa kế hoạch. Thiếu thì 400. |
| `fileName` | Tên file kế hoạch. |
| `action` | `approve`, `reject` hoặc `cancel`. |
| `feedback` | Góp ý khi `reject`. |
| `model` | Model dùng để chạy lượt tiếp theo. |

- `approve` gửi prompt `approved` vào conversation.
- `cancel` gửi prompt `cancel plan`.
- `reject` gửi góp ý để agent cập nhật kế hoạch.

---

## 6b. Điều phối PM theo sự kiện

### `GET /api/delegation/settings`, `PUT /api/delegation/settings`

`GET` trả `{ok, settings}`; `PUT` nhận cùng dạng `settings` và trả `{ok, settings}` đã được kẹp giới hạn. Ngoài các trường cũ (`enabled`, `models`, `maxDepth`, `maxSubagents`, `maxConcurrentTotal`, `autoFallbackOnError`, `autoApprovePlan`, `defaultTimeoutSecs`, `maxTaskRetries`, `decisionTimeoutMins`, `maxVerifyRounds`, `complexityModels`) có:

- `coordinatorQuotaCeilingPct` (số nguyên 0..=100, mặc định 0, thiếu thì coi là 0; ngoài khoảng bị kẹp về 0..=100): **mức quota 5 giờ CÒN LẠI tối thiểu** (%, giữ tên trường cũ). `0` = tắt, mọi kiểm tra dưới đây bị bỏ qua. `> 0`: model dùng chung quota với điều phối viên (cùng CLI: tiền tố `claude-cli:`, `agy:` hoặc `codex:`; với agy chỉ khi cùng nhóm quota Gemini hoặc Claude/GPT) bị chặn giao việc khi quota 5h của CLI đó CÒN LẠI thấp hơn (`<`) mức này, để dành quota cho điều phối viên (ví dụ mức 20: còn 72% thì giao được, còn 15% bị chặn, còn đúng 20% vẫn giao được). Model điều phối viên là model hiện tại của conversation gốc. Quota đọc từ dữ liệu đã lưu (không gọi CLI); cửa sổ đã qua `resets_at` coi như còn 100%; **không có dữ liệu quota thì không chặn**. Model của CLI khác không bị ảnh hưởng.

Hiệu lực khi mức quota 5h còn lại tối thiểu > 0:

| Đường giao việc | Hành vi |
| :--- | :--- |
| Fallback chọn model kế tiếp khi worker đang chạy lỗi (`model` của task KHÔNG được để trống, xem dưới) | Model bị chặn bị bỏ qua, chọn model kế tiếp theo Priority. Không còn model khả dụng: `delegate_start` trả 409, task của kế hoạch chuyển `failed` với `failureKind: "quota_ceiling"` (`options` không có `resume`, có `quotaHint` và `suggestedModels` đã loại nhóm quota bị chặn) rồi phát `decision_required` để PM xử lý (`replace`, `skip`, `cancel`) |
| Khởi chạy task của kế hoạch đã gán `model` (kể cả sau `dependsOn`) | **Không** tự chọn lại model và không tạo worker: server trả lỗi `quota_ceiling` ngay, đánh dấu task `failed` với `failureKind: "quota_ceiling"`, `options` chỉ gồm `replace`, `skip`, `cancel` (không có `resume`), kèm `quotaHint` tiếng Việt và `suggestedModels` đã loại CLI/nhóm quota bị chặn, rồi phát `decision_required` để PM xử lý (gọi `delegate_quota`, rồi `pm_add_task` với `replaces` và model CLI khác, hoặc `pm_skip_task`, hoặc chờ quota hồi / hạ mức tối thiểu) |
| `suggestedModels` của `task_failed` | Đã loại model bị chặn; với `rate_limit` và `quota_ceiling`, loại thêm mọi model cùng nhóm quota với model lỗi |
| `POST /api/delegation/start`, `POST /api/delegation/plan` (task có `model`), `POST /api/delegation/plan/add-task` (kể cả `replaces`), `POST /api/delegation/plan/edit` (sửa/thêm task có `model`), `POST /api/delegation/reply` đổi `model` | Chỉ định rõ model bị chặn thì từ chối bằng HTTP 409 và KHÔNG tạo task: `Model <id> bị chặn: cùng CLI với điều phối viên và quota 5h còn lại X% < mức tối thiểu Y%. Chọn model của CLI khác.` |
| Bảng Priority trong `<muop-pm-context>` | Dòng model bị chặn ghi `Bỏ qua (cùng CLI điều phối, quota 5h còn lại X% < mức tối thiểu Y%)` |

`GET /api/delegation/models` trả thêm `coordinatorQuotaCeilingPct`.

**Model của tài khoản agy sandbox trong điều phối (2026-12-26).** Id model có thể mang tài khoản ở cuối: `agy:<model>@<accountId>` (ví dụ `agy:gemini-4-neon-high@sb-6bb2a3d3dc4d`); không hậu tố = tài khoản chính. Dạng này dùng ở bảng Priority, `model` của task/kế hoạch, `assignedModel` và điều phối viên (`coordinatorModel`). Server tách hậu tố ở cửa gửi lượt (`chat::provider::normalize_account_model`): model gửi cho `agy` luôn sạch, tài khoản đi vào `agyAccountId` (người dùng chọn tường minh thắng). Hệ quả: quota, ngưỡng tối thiểu của điều phối viên, `running`/`maxConcurrent` và `delegate_quota` tính riêng từng tài khoản (`providers[]` có dòng `agy@<accountId>-gemini` / `-claude-gpt`, nhãn `Agy · <nhãn> · <nhóm>`); model khác tài khoản với điều phối viên không bị ngưỡng chặn. `GET /api/delegation/models` trả thêm `accountId` (null = tài khoản chính). `POST /api/delegation/reply` đổi sang model của tài khoản khác với worker đang có trả 409 (tạo task thay thế bằng `pm_add_task` + `replaces`). Danh sách model Dev để cấu hình lấy từ `agySandboxModels` của `GET /api/meta`; app ghép thành `agy:<model>@<accountId>`.

### `GET /api/delegation/quota?conversationId=<id>` (tool MCP `delegate_quota`)

Chỉ đọc quota đã lưu (DB), không gọi CLI. `conversationId` là root hoặc thành viên của chuỗi (tool MCP nhận `parentConversationId`). Phản hồi `{ok, coordinatorModel, ceilingPct, providers, models, advice}`:

- `coordinatorModel`, `ceilingPct`: điều phối viên hiện tại của cây và mức quota 5h còn lại tối thiểu (`coordinatorQuotaCeilingPct`, 0 = tắt).
- `providers[]`: gộp theo nhóm quota thực (`claude-cli`, `agy-gemini`, `agy-claude-gpt`, `codex`; chỉ có khi đã có dữ liệu quota hoặc có model của CLI đó trong bảng Priority). Nhóm sandbox dùng khóa có hậu tố `@<accountId>` và nhãn tài khoản. Mỗi mục có `provider`, `label`, `sharedWithCoordinator`, `runningTasks` (task `queued`/`running` của cây dùng nhóm quota này), `remainingPct` (quota 5h còn lại, hoặc `null`), `fiveHour` và `weekly` (`{usedPct, remainingPct, resetsAt}` hoặc `null` khi không có dữ liệu; cửa sổ đã qua `resetsAt` coi như còn 100% và `resetsAt: null`), `blockedByCeiling` (quota 5h còn lại < mức tối thiểu), `reason` (rỗng khi không bị chặn).
- `models[]`: bảng Priority hiện hành: `model`, `available`, `reason` (rỗng khi khả dụng; gồm lý do quota 5h còn lại dưới mức tối thiểu), `running`, `maxConcurrent`, `quotaPct` (quota còn lại, hoặc `null`), `remainingPct` (quota 5h còn lại, hoặc `null`).
- `advice[]`: câu khuyên tiếng Việt (CLI của điều phối viên đang bị chặn do quota 5h còn lại thấp, CLI hết quota, CLI ít việc nhất không phải của điều phối viên, và nhắc quota chỉ là cổng chặn, không dồn việc vào một CLI chỉ vì còn nhiều quota).

**`model` của mỗi task là BẮT BUỘC** ở `POST /api/delegation/plan`, `plan/add-task`, `plan/edit` (task thêm mới hoặc sửa `model`): điều phối viên tự chọn Model ID theo bảng Priority + `delegate_quota`; để trống trả 400 `Task '<id>' thiếu `model`…`, không ghi gì. Schema MCP `delegate_submit_plan`/`pm_add_task` đánh dấu `model` là `required`. Server chỉ còn tự chọn model khi fallback lúc worker đang chạy lỗi.

`POST /api/delegation/plan/edit-task` `{ planId, task: { id, title?, role?, model?, scopeFiles?, dependsOn?, prompt?, acceptanceCriteria?, estimatedComplexity? } }` (MCP `pm_edit_task`): điều phối viên sửa MỘT task CHƯA khởi chạy (`planned`) của kế hoạch `executing`/`needs_fix`, trường không gửi thì giữ nguyên. Nguyên tử: task đã chạy/xong/lỗi hoặc kế hoạch không chạy 409; `model` rỗng, `dependsOn` sai/tự trỏ/vòng lặp, title/prompt rỗng, không có thay đổi: 400; model cùng CLI điều phối viên dưới mức quota tối thiểu: 409; không tồn tại task: 404. Sau khi ghi, server tính lại wave và giao việc cho task đã sẵn sàng. Kế hoạch chờ duyệt vẫn dùng `pm_edit_plan`.

Khối `<muop-pm-context>` (`PM_PROTOCOL` 10 (thêm `health_check`; 9: `pm_edit_task`; 8: bắt buộc điền `model` từng task; trước đó 7, bổ sung hướng dẫn xử lý `quota_ceiling` và `test_failed` sau `pm_edit_plan` ở protocol 6) hướng dẫn model chính gọi `delegate_quota` trước khi nộp kế hoạch, trước khi đổi model (`pm_add_task`/`delegate_reply`) và trước khi xử lý `task_failed`/`decision_required`. Sự kiện `task_failed` với `failureKind: "rate_limit"` hoặc `"quota_ceiling"` có thêm `quotaHint` (chuỗi tiếng Việt: nhắc gọi `delegate_quota`, đổi sang CLI khác bằng `pm_add_task` với `replaces`; riêng `quota_ceiling` nói rõ task chưa khởi chạy, không có `resume`, có thể `pm_skip_task` hoặc chờ quota reset / hạ mức tối thiểu) và `suggestedModels` đã bỏ mọi model cùng nhóm quota bị ảnh hưởng. Với `quota_ceiling`, PM KHÔNG dùng `delegate_reply` và không ép model cùng CLI; với `test_failed`, PM đọc `issues`/`recommendations`/`fixHint`, tạo worker sửa lỗi (`role: coder`) rồi giao lại kiểm tra, không tự sửa mã sản xuất trong lượt PM.

### `GET /api/delegation/pm-mode?conversationId=<id>`

Trả `{ ok, status }` (`PUT` cùng route nhận `{ conversationId, enabled }` và trả cùng dạng). `status` gồm `conversationId`, `rootConversationId`, `enabled`, `featureEnabled`, `depth`, `maxDepth`, `usedSubagents`, `maxSubagents`, `remainingSubagents`, `runningSubagents`, `maxConcurrentTotal` và `lock`.

`lock` là `null` khi không có kế hoạch đang chạy, hoặc `{ "planId", "status", "total", "completed", "running" }` khi kế hoạch của root chuỗi đang `approved`/`executing`/`verifying`/`needs_fix` (client dùng để khóa nút PM, model và mức suy nghĩ; tin nhắn không bị khóa). `total` không tính task `superseded`; `completed` gồm task `completed` và `skipped`; `running` là task đang chạy. Client đối soát trạng thái khóa bằng trường này sau khi mở conversation, kết nối lại hoặc nhận lỗi `pmLocked`.

### `GET /api/delegation/events?parentId=<id>&afterSeq=0&timeoutSecs=0`

`parentId` là ID conversation hoặc root. Server tra root như `GET /api/delegation/list` và đọc nhật ký theo conversation đã nộp kế hoạch mới cập nhật nhất của root. Khi chưa có kế hoạch, server đọc nhật ký của root. `afterSeq` (mặc định 0) xác nhận mọi sự kiện có `seq <= afterSeq`. Server lưu mốc xác nhận lớn nhất trong SQLite. Sự kiện đã xác nhận được giữ lại tối đa 500 mục mỗi nhật ký.

**`peek=true` (chỉ đọc lịch sử, dùng cho UI và script đối soát):** trả mọi sự kiện có `seq > afterSeq` còn lưu (tối đa 500), kể cả sự kiện model đã xác nhận. Chế độ này KHÔNG ack, KHÔNG đánh dấu waiter (không chặn đường đánh thức), KHÔNG tính `idlePolls` và không chờ (`timeoutSecs` bị bỏ qua). Không có `peek` thì `afterSeq` luôn là ack và chỉ trả sự kiện chưa xác nhận của model.

Server trả ngay khi đã có sự kiện chưa xác nhận. Khi chưa có, server chờ tối đa `timeoutSecs` (0–25 giây, mặc định 0) để mở lô, rồi dành 300 ms để gom sự kiện đến gần nhau. Sự kiện được trả theo thứ tự `seq` tăng dần.

```json
{
  "ok": true,
  "events": [],
  "nextSeq": 42,
  "idle": true,
  "idlePolls": 12,
  "suggestion": "yield",
  "running": 1,
  "pendingDecisions": [],
  "tasks": [
    {"planTaskId": "T1", "taskId": "dt-123", "title": "Sửa phân trang", "status": "running", "model": "claude-cli:sonnet"}
  ]
}
```

- `nextSeq` là mốc của sự kiện cuối trong lô, hoặc mốc đã xác nhận nếu lô rỗng. Gửi lại làm `afterSeq` sau khi xử lý hết lô.
- `idlePolls` đếm các lần liên tiếp có lô rỗng và về 0 khi nhận sự kiện. `suggestion` là `"yield"` từ lần rỗng thứ 12, còn lại là chuỗi rỗng.
- `running` đếm task `queued` hoặc `running` trong kế hoạch hiện tại. `tasks` liệt kê mọi task trong kế hoạch. `taskId` rỗng trước khi gắn worker. `pendingDecisions` liệt kê task đang cần PM xử lý, mỗi mục gồm `planTaskId`, `taskId`, `failureKind` và `error`.

### `POST /api/delegation/plan/add-task`

Body gồm `planId`, `task` và `replaces` (tùy chọn). `task` dùng cùng dữ liệu với task trong `POST /api/delegation/plan`. Các trường bắt buộc là `id`, `title` và `prompt`. Các trường tùy chọn gồm `role`, `preferredRoleHint`, `model`, `scopeFiles`, `dependsOn`, `acceptanceCriteria` và `estimatedComplexity` (`small`, `medium`, `large`). `scopeFiles`, `dependsOn` và `acceptanceCriteria` là mảng chuỗi. `dependsOn` chứa ID task trong kế hoạch. Bỏ trống `model` để chọn theo Priority.

Khi có `replaces`, server đánh dấu task lỗi hoặc đang bị chặn bằng ID đó là `superseded` và chuyển các phụ thuộc sang task mới. Trả `{ok, plan}`.

### `POST /api/delegation/task/skip`

Body `{planId, planTaskId, reason, unblockDependents}`. Bỏ qua task lỗi hoặc bị chặn. Nếu `unblockDependents=true`, task phụ thuộc được chạy khi đủ điều kiện. Nếu `false`, server hủy các task phụ thuộc còn chờ hoặc bị chặn. Trả `{ok, plan}`.

### `POST /api/delegation/plan/cancel`

Body `{ "planId": "...", "reason": "..." }` (`reason` tùy chọn). Hủy kế hoạch đang `approved`/`executing`/`verifying`/`needs_fix` và **ngắt ngay mọi worker con đang chạy**: dừng lượt chat của worker, đánh dấu task `cancelled`, hủy task đang chờ/bị chặn, đóng kế hoạch `cancelled` (sự kiện `plan_closed`). Trả `{ ok, plan, status }`; kế hoạch đã kết thúc trả 409 `Kế hoạch đã kết thúc.`. Khác `POST /api/delegation/plan/reject` (chỉ từ chối kế hoạch `pending_approval`/`approved`, không ngắt worker). Khóa chat mở khi kế hoạch `cancelled`. Flutter: nút **Hủy kế hoạch** trên banner khóa của composer (có hộp xác nhận, nhãn "Đang hủy…") và nút **Hủy plan** ở thẻ quyết định trên sơ đồ PM.

### `POST /api/delegation/plan/verify-report`

Body `{planId, verdict, notes, failedTasks}`. Gửi sau khi thực hiện các bước trong `verify_requested`. `verdict` nhận `pass` hoặc `fail`. `notes` ghi kết quả kiểm chứng và `failedTasks` là mảng ID task trong kế hoạch. Khi `pass`, `failedTasks` phải rỗng và kế hoạch đóng. Khi `fail`, kế hoạch chuyển sang `needs_fix` để sửa tiếp, hoặc đóng với `unresolved` nếu đã hết số vòng kiểm chứng. Trả `{ok, plan}`.

### `POST /api/delegation/plan/task-note`

Body `{planId, planTaskId, note}`. Đặt ghi chú của người dùng cho một bước của kế hoạch đang chờ duyệt (`pending_approval`; kế hoạch khác trả 409). `note` rỗng là xóa ghi chú. Ghi chú mới đặt `noteStatus` = `open` và xóa `coordinatorReply` cũ của bước đó. Trả `{ok, plan}`. Không phát sự kiện; người dùng gửi yêu cầu sửa bằng `plan/request-revision`.

### `POST /api/delegation/plan/request-revision`

Body `{planId, generalNote?}`. Người dùng yêu cầu điều phối viên sửa kế hoạch đang chờ duyệt. Cần ít nhất một bước có `noteStatus` = `open` hoặc `generalNote` không rỗng; không có thì trả 400. Kế hoạch không ở `pending_approval` thì trả 409. Thành công đặt `revisionRequested` = `true` và phát `plan_revision_requested` (đánh thức điều phối viên). Trả `{ok, plan}`.

### `POST /api/delegation/plan/edit`

Body `{planId, goal?, assumptions?, verificationSteps?, tasks?, removeTaskIds?, replies?}` (cùng dạng với tool MCP `pm_edit_plan`; `parentConversationId` được server bỏ qua):

- Chỉ dùng khi kế hoạch ở `pending_approval`; trạng thái khác trả 409. Kế hoạch vẫn ở `pending_approval` sau khi sửa, không cần reject rồi nộp lại.
- Trường không gửi thì giữ nguyên. `tasks[]` có `id` đã tồn tại thì chỉ đổi các trường được gửi (`title`, `role`, `model`, `scopeFiles`, `dependsOn`, `prompt`, `acceptanceCriteria`, `estimatedComplexity`); `id` mới thì thêm task và bắt buộc có `title` và `prompt`. Model rỗng để server tự chọn lại theo Priority.
- `removeTaskIds`: chỉ xóa task đang `planned` hoặc `queued`; xóa task còn phụ thuộc vào task bị xóa thì phải sửa `dependsOn` trong cùng yêu cầu.
- `replies[]` `{planTaskId, reply}`: ghi `coordinatorReply` của từng bước. Bước có ghi chú đang mở chuyển `noteStatus` = `addressed`. Mỗi `planTaskId` chỉ nên xuất hiện một lần.
- Yêu cầu không có thay đổi nào trả 400. Sau khi sửa, số `revision` tăng thêm 1 và `revisionRequested` về `false`.
- Thao tác nguyên tử: lỗi kiểm tra thì không ghi gì. Tối đa 100 task mỗi kế hoạch (409 nếu vượt).
- Thành công phát `plan_revised` và trả `{ok, plan, revision}`.

Trường mới trong DTO kế hoạch:

- `PmPlanDto.revision`: số lần kế hoạch đã được sửa khi chờ duyệt.
- `PmPlanDto.revisionRequested`: người dùng đã yêu cầu sửa và chưa có bản sửa mới.
- Mỗi phần tử `PmPlanDto.tasks[]`: `userNote` (ghi chú của người dùng), `noteStatus` (`""` không có ghi chú, `open` đang chờ, `addressed` đã trả lời) và `coordinatorReply` (phản hồi của điều phối viên).

`GET /api/delegation/plan` và tool MCP `delegate_plan_status` trả đủ các trường trên.

### `POST /api/delegation/coordinator/switch`

Đổi điều phối viên (PM) của kế hoạch đang chạy, ví dụ khi model điều phối bị giới hạn. Body `{conversationId, model, reason?, clientMessageId?}`. `conversationId` là root hoặc một thành viên của chuỗi conversation; `model` phải có trong danh sách model hiện có (`GET /api/meta`); `reason` mặc định là "không còn phản hồi / hết quota"; `clientMessageId` khử trùng khi gửi lại cùng yêu cầu.

Quy trình: (1) kiểm tra root có kế hoạch PM `pending_approval`/`approved`/`executing`/`verifying`/`needs_fix`; (2) nếu chuỗi điều phối đang có lượt chạy thì dừng và chờ stream kết thúc tối đa 15 giây (không dừng worker con của kế hoạch); (3) gửi khối `<muop-pm-coordinator-takeover>` tới model mới bằng cùng đường với `POST /api/chat/send` (`pmMode: true`, mã tin `pm-coordinator:<root>:<…>`, được miễn khóa `pmLocked`): cùng provider và cùng tài khoản thì dùng conversation hiện tại, khác provider hoặc tài khoản thì bàn giao theo mục 23; (4) lưu model vào `conversation_models` và ghi sự kiện `coordinator_changed`.

Khối chuyển giao gồm `planId`, trạng thái và mục tiêu kế hoạch, danh sách task (id, tiêu đề, trạng thái, model, `taskId`), quyết định đang chờ và hạn, tối đa 20 sự kiện gần nhất (kể cả đã ack, đánh dấu sự kiện chưa ack), mốc `ackedSeq`, và `parentConversationId` BẮT BUỘC dùng là root của chuỗi (không phải id conversation thành viên). Việc cần làm ngay: `delegate_plan_status`, rồi `pm_next_event(parentConversationId=<root>, afterSeq=<ackedSeq>)` và tiếp tục vòng lặp.

Thành công: `{ok: true, conversationId, model, plan, stopped, duplicate}`. `conversationId` luôn là root; `stopped` là có lượt của điều phối viên cũ bị dừng; `duplicate` là `true` khi `clientMessageId` đã được xử lý trước đó (không dừng, không gửi lại). Lỗi (`{ok: false, error}`, tiếng Việt): `400` thiếu `conversationId`/`model` hoặc model không có trong danh sách; `409` không có kế hoạch PM đang hoạt động, điều phối viên cũ chưa dừng sau 15 giây, yêu cầu cùng mã đang xử lý, hoặc không gửi được lượt chuyển giao.

Sự kiện `coordinator_changed` có `payload` `{from, to, reason}` (`from` là model trước đó, có thể rỗng), thuộc nhật ký của kế hoạch và KHÔNG đánh thức model điều phối.

### `POST /api/delegation/reply`

Body `{taskId, prompt, model?}`. Tiếp tục conversation của sub-agent cho task đã có worker. `model` tùy chọn, bỏ trống để giữ model hiện tại. Model mới phải thuộc cùng provider. Muốn đổi provider thì tạo task thay thế. Trả `{ok, task, status}`.

### Sự kiện và payload

Mỗi sự kiện gồm `{seq, parentConversationId, planId, kind, taskId, createdAt, payload}`. `createdAt` theo RFC 3339. `taskId` rỗng với sự kiện cấp kế hoạch hoặc khi task chưa có worker. `planId` có thể rỗng với task giao độc lập.

| `kind` | Các trường trong `payload` |
| --- | --- |
| `plan_approved` | `autoApproved`. |
| `plan_rejected` | `reason`. |
| `task_started` | `planTaskId`, `title`, `model`. Khi tiếp tục task có thêm `retriesUsed`. |
| `task_completed` | `planTaskId`, `title`, `model`, `summary`, `filesModified`, `durationSecs`, `reportParsed` và `report` gồm `status`, `summary`, `filesChanged`, `checks`, `issues` (và `recommendations` nếu có). |
| `task_failed` | `planTaskId`, `title`, `model`, `failureKind`, `error`, `fallbackHistory`, `partial: {summary, filesModified}`, `retriesUsed`, `maxTaskRetries`, `options` (có thể gồm `resume`, `replace`, `skip`, `cancel`; riêng `quota_ceiling` không có `resume` vì task chưa có worker; `test_failed` có `resume` nếu chưa chạm `maxTaskRetries`), `suggestedModels` (với `rate_limit` và `quota_ceiling` đã loại mọi model cùng nhóm quota bị ảnh hưởng), `quotaHint` (chỉ khi `failureKind` là `rate_limit` hoặc `quota_ceiling`), `recommendations` (mảng khuyến nghị từ báo cáo tester, chỉ khi `failureKind` là `test_failed`), `fixHint` (gợi ý tiếng Việt cho PM sửa rồi test lại, chỉ khi `failureKind` là `test_failed`) và `reportParsed` (boolean). Khi đọc được báo cáo, `reportParsed=true` và `report` là object gồm `status`, `summary`, `filesChanged`, `checks`, `issues` (và `recommendations` nếu có) như trong `task_completed`. Khi báo cáo thiếu hoặc không hợp lệ, `reportParsed=false` và payload không có trường `report`. |
| `task_blocked` | `planTaskId`, `error` và `dependsOn` nếu bị chặn bởi task khác, hoặc `failureKind` nếu worker báo bị chặn. |
| `task_fallback` | `from`, `to` là hai model và `reason` là lý do đổi. |
| `task_cancelled` | `planTaskId`, `error`. Sự kiện từ worker có thêm `title`, `model`, `summary`. |
| `task_superseded` | `planTaskId`, `replacementPlanTaskId`. |
| `task_skipped` | `planTaskId`, `reason`, `unblockDependents`. |
| `decision_required` | `pending: [{planTaskId, taskId, failureKind, error}]` và `deadlineAt` (RFC 3339). |
| `verify_requested` | `round`, `maxVerifyRounds`, `tasks: [{planTaskId, title, status, summary, filesModified}]`, `filesModified`, `verificationSteps`, `failedTasks`. |
| `plan_closed` | `verdict` (`pass`, `unresolved`, `rejected`, `cancelled`), `notes`, `failedTasks`. |
| `coordinator_changed` | `from`, `to` (model điều phối trước và sau), `reason`. Không đánh thức. |
| `plan_revision_requested` | `planId`, `revision`, `notes: [{planTaskId, title, note}]` (các ghi chú đang mở) và `generalNote`. Đánh thức điều phối viên. |
| `plan_revised` | `planId`, `revision` (sau khi tăng), `changed`: danh sách như `goal`, `assumptions`, `verificationSteps`, `task:<id>` (sửa), `task+:<id>` (thêm), `task-:<id>` (xóa), `reply:<id>`. Không đánh thức. |

Socket.IO phát `pm:event` với `{parentConversationId, event}` sau khi ghi sự kiện. Dùng REST để đọc lại sự kiện khi kết nối lại và xác nhận bằng `afterSeq`.

### Báo cáo worker và quy tắc tester (`test_failed`)

- **Báo cáo `<muop-report>`**: worker kết thúc lượt bằng khối JSON `{"status":"done|blocked|failed","summary":"","filesChanged":[],"checks":[],"issues":[],"recommendations":[]}`. Trường `recommendations` (`Vec<String>`, mặc định rỗng) tùy chọn để tương thích với báo cáo cũ; khi có nội dung, trường này xuất hiện trong `report` của `task_completed` và `task_failed`.
- **Quy tắc riêng cho worker tester**: task trong kế hoạch có `role` (không phân biệt hoa thường) thuộc `tester`, `test`, `qa`, `review` hoặc `preferredRoleHint` chứa `tester` được chèn khối quy tắc trong prompt:
  1. Không sửa mã nguồn sản xuất; chỉ được tạo/sửa file test và tài liệu trong `scopeFiles`.
  2. Khi kiểm tra thất bại hoặc phát hiện lỗi: dừng ngay, không tự vá; báo `status: "failed"`, ghi từng lỗi cụ thể vào `issues` (lệnh đã chạy, đầu ra rút gọn, `file:dòng` nếu có) và ghi khuyến nghị giải quyết vào `recommendations` (file/hàm cần sửa, hướng sửa, loại worker nên giao, lệnh chạy lại kiểm tra).
  3. Khi mọi kiểm tra đạt: báo `status: "done"` với `checks` ghi kết quả thật.
- **Phân loại `failureKind: "test_failed"`**: khi báo cáo của worker tester có `status: "failed"` hoặc `status: "blocked"` kèm cả `issues` lẫn `recommendations`, task chuyển `failed` với `failureKind: "test_failed"` (không gộp vào `cli_error`/`worker_blocked`). Payload `task_failed` có `options` gồm `resume` (khi còn lượt `maxTaskRetries`), `replace`, `skip`, `cancel`, kèm `recommendations` (từ báo cáo) và `fixHint`: *"Tester phát hiện lỗi. Tạo task sửa lỗi bằng pm_add_task (role coder, scopeFiles theo khuyến nghị), rồi giao lại việc kiểm tra: pm_add_task task tester mới có dependsOn là task sửa lỗi và replaces là task tester này (hoặc delegate_reply để tester cũ chạy lại)."*
- **Quy trình PM sửa lỗi rồi test lại**: khi nhận `task_failed` (`failureKind: "test_failed"`) và `decision_required`, PM gọi `delegate_quota` chọn CLI, tạo task sửa lỗi bằng `pm_add_task` (`role: "coder"`, `scopeFiles` theo `recommendations`), rồi giao lại việc kiểm tra bằng `pm_add_task` tạo task tester mới với `dependsOn: ["<task sửa lỗi>"]` và `replaces: "<task tester lỗi>"` (task tester cũ chuyển `superseded`, các task phụ thuộc chuyển sang tester mới và chỉ chạy sau khi cả task sửa lỗi lẫn tester mới xong; kế hoạch không đóng `unresolved`), hoặc gọi `delegate_reply` để tester cũ chạy lại sau khi sửa xong.

### Vòng lặp MCP

Sau `delegate_submit_plan` hoặc sau khi kế hoạch được duyệt, gọi `pm_next_event({parentConversationId, afterSeq, timeoutSecs})`. Tool mặc định chờ 25 giây và kẹp `timeoutSecs` trong khoảng 1–25 giây. Xử lý hết lô rồi gọi lại với `afterSeq = nextSeq`. Nếu `suggestion="yield"` trước khi kế hoạch đóng, kết thúc lượt bằng một dòng trạng thái để server đánh thức khi có sự kiện. Các lần `idle=true` còn lại thì gọi lại ngay và giữ im lặng. Khi nhận `plan_closed`, xác nhận lô với `afterSeq = nextSeq` và `timeoutSecs=1` rồi gửi tổng kết cho người dùng.

`pm_add_task`, `pm_skip_task`, `pm_report_verification` và `delegate_reply` dùng cùng tham số với các body REST tương ứng. Tiếp tục gọi `pm_next_event` sau khi xử lý task hoặc gửi kết quả kiểm chứng.

`pm_edit_plan` gọi `POST /api/delegation/plan/edit` và nhận `parentConversationId`, `planId` (bắt buộc), các trường sửa, `removeTaskIds` và `replies`. Dùng khi nhận `plan_revision_requested` hoặc khi tự thấy cần chỉnh kế hoạch đang chờ duyệt: đọc `notes` và `generalNote`, rồi trả lời từng ghi chú đang mở trong `replies`. Không nộp lại bằng `delegate_submit_plan` và không reject rồi nộp lại. Sau khi sửa, nhả lượt bằng một dòng trạng thái chờ duyệt; server đánh thức bằng `plan_approved`. `delegate_plan_status` trả nguyên kế hoạch, gồm `revision`, `revisionRequested` và các trường ghi chú của từng task.

## 7. Tương tác Claude Code

Các tương tác `AskUserQuestion` và `ExitPlanMode` của Claude Code đang chờ người dùng trả lời.

### `GET /api/claude/pending?id=<conversationId>`

Alias: `conversationId`.

```json
{
  "ok": true,
  "conversationId": "...",
  "pending": {
    "conversationId": "...",
    "toolUseId": "toolu_...",
    "kind": "question | plan",
    "createdAt": "...",
    "questions": [ { "question": "...", "header": "...", "multiSelect": false, "options": [ { "label": "...", "description": "..." } ] } ],
    "plan": "<markdown>"
  }
}
```

`pending` là `null` khi không có gì chờ. Không trả về khi lượt đang chạy.

### `POST /api/claude/respond`

Body `ClaudeInteractionResponse`:

| Trường | Ghi chú |
| :--- | :--- |
| `conversationId` | Conversation đang chờ. Thiếu thì 400. |
| `toolUseId` | Phải khớp với `pending.toolUseId`, nếu không trả 409. |
| `projectPath`, `model` | Dùng để chạy lượt tiếp theo. |
| `answers` | Với `question`: `[ { "question", "answer" } ]`. |
| `decision` | Với `plan`: `approve`, `cancel` hoặc `feedback`. |
| `feedback` | Nội dung góp ý khi `decision = feedback`. |

Lỗi: 409 khi tương tác không còn chờ hoặc phiên đang chạy; 400 khi thiếu câu trả lời hoặc lỗi khác.

---

## 8. Câu hỏi AI (agy)

### `GET /api/ai-questions?conversationId=<id>`

Trả `{ "ok", "conversationId", "questions": [AIQuestion], "error" }`. `AIQuestion`: `id`, `conversationId`, `stepIndex`, `question`, `createdAt`, `answeredAt`, `answer`, `isPending`. Thiếu `conversationId` trả 400.

### `POST /api/ai-questions/answer`

Body: `{ "questionId": "...", "answer": "..." }`. Ghi câu trả lời, phát `ai-question:answered` và trả `AIQuestionResponse` (`questionId`, `answer`). Body không đọc được hoặc JSON sai trả 400.

---

## 9. Model theo conversation

Dữ liệu lưu trong SQLite `~/.local/share/muop-agent/muop-agent.db`.

### `POST /api/conversation/title`

Gửi `{"conversationId":"conv-123","title":"Kế hoạch"}`. Máy chủ cắt khoảng trắng hai đầu, từ chối mã rỗng, tiêu đề rỗng hoặc chứa ký tự điều khiển (HTTP 400). Thành công trả `{"ok":true,"conversationId":"conv-123","title":"Kế hoạch"}`. Tiêu đề riêng của Mướp được lưu trong SQLite, xuất hiện ở `GET /api/sessions`, `GET /api/session?id=...` và `sessions:list`. Lịch sử gốc của provider giữ nguyên.

### `GET /api/conversation/model?id=<conversationId>`

Trả `{ "conversationId", "model" }`. Thiếu `id` trả 400.

### `POST /api/conversation/model`

Body `{ "conversationId", "model" }`. Phản hồi `{ "ok", "conversationId", "model" }`. Thiếu một trong hai trả 400; lưu lỗi trả 500.

### `GET /api/conversation/cli-account?id=<conversationId>`, `PUT /api/conversation/cli-account`

GET đọc liên kết (chấp nhận alias query `conversationId`) và trả `{ ok: true, conversationId, provider, accountId }`. Khi chưa gắn, `provider` và `accountId` là `null`.

PUT nhận `{ conversationId, provider?, accountId? }` và trả cùng dạng. Khi gắn sandbox, `provider` là `claude-cli` (alias `claude`) hoặc `codex`, `accountId` là `sb-...`. Khi gỡ, bỏ `accountId` hoặc gửi `null`, chuỗi rỗng hay `main`. Phản hồi PUT khi gỡ có `accountId: null` và trả provider chuẩn nếu đã gửi. PUT ghi liên kết trong DB. Đổi tài khoản của chat đã có lịch sử dùng luồng bàn giao ở mục 23.

Lỗi trả `{ ok: false, error }` với 400 khi thiếu id hoặc tham số không hợp lệ, 404 khi sandbox không tồn tại, 409 khi conversation còn lượt chạy và 500 khi lỗi nội bộ.

### `POST /api/model/context-limit`

Sửa tay giới hạn context của một model. Body `{ "model": "claude-cli:...", "limit": 1000000 }` (`limit` > 0). Lưu với nguồn `manual`, không bị quét ghi đè. Phản hồi `{ "ok", "model", "limit" }`.

---

## 10. File trên server

Đường dẫn là đường dẫn tuyệt đối trên máy server. Các endpoint này không có kiểm tra giới hạn thư mục riêng.

### `GET /api/files/list?path=<dir>&showHidden=<bool>`

> Giữ cho client cũ. App không còn dùng endpoint này để duyệt thư mục: dùng `POST /api/sftp/local` + `/api/sftp/list` (xem mục 20).

Phản hồi `ServerDirListResponse`: `{ "ok", "currentPath", "parentPath", "entries": [ServerFileEntry], "error" }`. `ServerFileEntry`: `name`, `path`, `isDir`, `size`, `modifiedAt`, `permissions`.

### `GET /api/files/read?path=<file>`

Tham số `path` là đường dẫn tuyệt đối của tệp trên server. Phản hồi `ServerFileReadResponse` gồm `ok`, `path`, `name`, `size`, `mtimeMs`, `truncated`, `isBinary`, `isImage`, `content`, `gitDiff`, `error`.

- `size` là kích thước đầy đủ tính theo byte. `mtimeMs` là thời điểm sửa cuối theo mili giây Unix và có giá trị `0` khi thiếu metadata. Dùng giá trị này làm `expectedMtimeMs` khi lưu có kiểm tra phiên bản.
- `truncated` là `true` khi dữ liệu đọc vượt giới hạn 5 MB (5 × 1024 × 1024 byte). Với tệp văn bản, `content` chỉ chứa phần xem trước trong giới hạn đó, được giải mã UTF-8 và thay byte lỗi bằng ký tự thay thế. Tệp nhị phân có `content` rỗng.
- `path` thiếu hoặc không hợp lệ trả HTTP 400. Tệp không tồn tại thường trả HTTP 404. Nếu còn diff xóa tệp so với `HEAD`, server trả HTTP 200 với `ok: true` và `gitDiff`. Lỗi đọc trả HTTP 500. `mtimeMs` và `truncated` mặc định là `0` và `false` khi phản hồi chỉ có diff hoặc báo lỗi.

### `GET /api/files/lines?path=<file>&offset=<dòng>&limit=<số dòng>`

Đọc một đoạn dòng của tệp văn bản mà không nạp cả tệp. Server đánh chỉ mục byte offset của từng dòng (cache theo mtime và kích thước). `limit` mặc định 200, tối đa 400. Mỗi dòng được cắt tối đa 2000 ký tự.

```json
{
  "ok": true,
  "path": "...",
  "name": "...",
  "size": 86745462,
  "isBinary": false,
  "totalLines": 36310,
  "offset": 0,
  "lines": ["..."],
  "hasMore": true,
  "gitDiff": "...",
  "error": ""
}
```

`gitDiff` chỉ có khi `offset = 0`, cắt tối đa 200KB, và bỏ qua với file lớn hơn 20MB. Tệp nhị phân trả `isBinary: true` và không có dòng.

### `GET /api/files/download?path=<file>`

> Giữ cho client cũ và ảnh xem trước (URL trực tiếp). App tải file bằng `/api/sftp/download/prepare` + `GET /api/sftp/download/{id}` (mục 20) để có tiến trình.

Tải file với `Content-Type` theo đuôi, `Content-Length` và `Cache-Control: no-cache`. Thiếu `path` trả 400; file không tồn tại trả 404 kèm JSON lỗi.

### Thao tác ghi tệp và thư mục

Bốn endpoint POST dưới đây nhận JSON (`Content-Type: application/json`). `path`, `from` và `to` phải là đường dẫn tuyệt đối, không chứa ký tự NUL. Server chuẩn hóa các thành phần `.` và `..` trước khi thao tác. Các thao tác từ API được xử lý tuần tự trên luồng blocking.

Phản hồi nghiệp vụ dùng HTTP 200 với ba trường chung `ok` (boolean), `error` (thông báo) và `errorCode` (mã lỗi). Khi thành công, `error` và `errorCode` là chuỗi rỗng. Các trường đường dẫn trong phản hồi lặp lại giá trị gửi lên. Với `create`, `rename` và `delete`, yêu cầu JSON sai cấu trúc hoặc sai kiểu dữ liệu bị bộ trích xuất JSON của Axum từ chối theo mã HTTP tương ứng.

#### `POST /api/files/write`

- Gửi `path` và `content` (chuỗi UTF-8 đầy đủ). `expectedMtimeMs` là số nguyên tùy chọn. `create` là boolean, mặc định `false`. Với `create: true`, server cho phép tạo mới nếu tệp chưa tồn tại và thư mục cha đã có. Nếu tệp đã tồn tại, quy tắc ghi đè và đối chiếu mtime vẫn áp dụng. Nếu `create: false` và tệp không tồn tại, server trả `not_found`. Đích đang tồn tại phải là tệp thường.
- Nội dung tối đa 5 MB (5 × 1024 × 1024 byte UTF-8). Body JSON có giới hạn riêng bằng sáu lần giới hạn nội dung cộng 64 KiB để chừa chỗ cho escape. Vượt một trong hai giới hạn trả `too_large`. JSON không hợp lệ trả `invalid_request`.
- Khi có `expectedMtimeMs`, server so sánh với mtime hiện tại trước khi ghi và đối chiếu lại sau khi đồng bộ tệp tạm, ngay trước lúc thay thế đích. Với đích chưa tồn tại và `create: true`, mtime dùng để so là `0`. Lệch mtime trả `ok: false`, `errorCode: "conflict"`, `conflict: true` và `mtimeMs` hiện tại. Bỏ `expectedMtimeMs` hoặc gửi `null` sẽ bỏ qua kiểm tra mtime. Server ghi vào tệp tạm cùng thư mục rồi đổi tên để thay thế nguyên tử, đồng thời giữ mode quyền của tệp cũ khi ghi đè.
- `createOnly` là boolean, mặc định `false`. Khi `true`, server chỉ ghi nếu đích chưa có mục nào: bỏ qua `create` và `expectedMtimeMs`, không so mtime và không ghi đè. Đích đã tồn tại dưới bất kỳ dạng nào (tệp thường, thư mục, hoặc symlink kể cả symlink treo) thì trả `ok: false`, `errorCode: "exists"`, `conflict: false`, `size: 0`, `mtimeMs: 0`, và đích giữ nguyên. Dùng để khôi phục tệp đã bị xóa mà không ghi đè tệp mới đã xuất hiện cùng đường dẫn.
- Cơ chế (`server/src/files/ops.rs`, hàm `write_file`): nội dung được ghi vào tệp tạm cùng thư mục như mọi lần ghi, rồi đưa vào đích bằng phép đổi tên không ghi đè của hệ điều hành: `renameat2` với `RENAME_NOREPLACE` trên Linux, `renamex_np` với `RENAME_EXCL` trên macOS. Kiểm tra tồn tại trước đó chỉ để trả lỗi sớm; phép đổi tên không ghi đè mới là chốt chặn, nên tệp xuất hiện giữa hai bước vẫn không bị ghi đè và trả `exists`. Tệp tạm được dọn khi lỗi. Nếu hệ thống tệp không hỗ trợ cờ này, server trả `io_error` và không rơi về ghi đè. Thư mục cha thiếu trả `not_found`, như với `create`.
- **Giới hạn bảo đảm của kiểm tra mtime** (áp dụng khi có `expectedMtimeMs`, không áp dụng cho `createOnly`). Đây là nỗ lực phát hiện xung đột tốt nhất có thể, không phải khóa tuyệt đối với tiến trình ngoài (trình soạn thảo khác, `agy`, Claude, script). Mutex của API chỉ tuần tự hóa các lệnh ghi trong tiến trình muop-agent. Server so mtime hai lần: lần đầu trước khi ghi (theo mili giây), lần hai ngay trước khi đổi tên (theo nano giây, so với lần stat đầu). Khoảng giữa lần stat cuối và `rename(2)` không được bảo vệ, vì phép thay thế đích không có điều kiện, nên thay đổi ghi vào đúng khoảng đó có thể bị ghi đè mà không báo. Độ phân giải mtime của hệ thống tệp cũng có thể quá thô để thấy hai lần sửa cách nhau rất ngắn với cùng kích thước. Server không hoán đổi rồi hoàn tác để kiểm tra kỹ hơn, vì bản lỗi sẽ lộ ra và hoàn tác có thể ghi đè một lượt sửa khác.
- Phản hồi thêm `path`, `size` (byte đã ghi), `mtimeMs` mới và `conflict: false` khi thành công. Khi lỗi, `size` là `0`. Ngoài lỗi `conflict`, `mtimeMs` là `0` và `conflict` là `false`.

#### `POST /api/files/create`

Gửi `path` và `kind` (`"file"` tạo tệp rỗng, `"dir"` tạo thư mục). Server tạo các thư mục cha còn thiếu. Đích đã tồn tại trả `exists`. Giá trị `kind` khác hai giá trị trên trả `invalid_kind`. Phản hồi thêm `path`.

#### `POST /api/files/rename`

Gửi `from` và `to`. Áp dụng cho cả tệp và thư mục, tạo thư mục cha của đích nếu thiếu. Nguồn không tồn tại trả `not_found`. Đích đã tồn tại trả `exists` và được giữ nguyên. Phản hồi thêm `from` và `to`.

#### `POST /api/files/delete`

Gửi `path` và `permanent` (boolean, mặc định `false`). Phản hồi thêm `path` và `trashed`, chỉ `true` khi đã chuyển vào thùng rác.

- Mặc định chuyển vào thùng rác của người chạy server. Linux dùng `$XDG_DATA_HOME/Trash` nếu `XDG_DATA_HOME` là đường dẫn tuyệt đối, nếu không dùng `~/.local/share/Trash`, kèm hồ sơ `.trashinfo`. macOS dùng `~/.Trash`. Nếu không chuyển được, server trả `trash_unavailable` và giữ mục tại chỗ. Chuyển sang xóa vĩnh viễn cần một yêu cầu riêng với `permanent: true`.
- `permanent: true` xóa tệp hoặc xóa đệ quy thư mục. Với symlink ở đích, thao tác xóa symlink. Mã `protected` áp dụng cho `/`, đường dẫn ngay dưới `/` hoặc thư mục home của người chạy server. Với thư mục, server còn kiểm tra các vị trí này trên đường dẫn đã giải symlink.

Các mã lỗi khác gồm `invalid_path` (đường dẫn hoặc loại đích không hợp lệ), `not_found` (nguồn hoặc thành phần đường dẫn không tồn tại), `exists` (đích đã tồn tại), `permission_denied` (thiếu quyền) và `io_error` (lỗi I/O khác).

---

## 11. Đăng nhập agy

Trạng thái đăng nhập là `AgyAuthEvent`:

```json
{
  "ok": true,
  "phase": "idle | logged_out | unknown | login_terminal | logged_in | failed | cancelled | expired",
  "loggedIn": false,
  "loginUrl": "",
  "loginStage": "waiting_link | awaiting_token | verifying | awaiting_terms | ''",
  "error": "",
  "sshSessionId": "",
  "sshHostId": 0,
  "verificationUrl": "",
  "verificationMessage": ""
}
```

- `login_terminal`: đang có terminal chạy `agy` (`sshSessionId`) để người dùng đăng nhập; dùng socket `ssh:attach` để hiện terminal.
- `verificationUrl` / `verificationMessage`: có khi agy báo `VALIDATION_REQUIRED` (cần xác minh tài khoản). Sau khi người dùng mở link, gọi `POST /api/agy/verification/recheck` (`{ok, verified, verificationUrl, message, ...}`).
- Mã Google dán vào app đi qua `POST /api/agy/auth/login/submit`. Mã trống, có khoảng trắng hoặc không có terminal thì `ok: false`, phase giữ nguyên.

| Method | Path | Ghi chú |
| :--- | :--- | :--- |
| GET | `/api/agy/auth/status` | Trạng thái hiện tại (`AgyAuthEvent`). |
| POST | `/api/agy/auth/check` | Kiểm tra đã đăng nhập chưa; nếu đang có terminal và đã vào màn chat thì kết thúc luồng. |
| POST | `/api/agy/auth/logout` | Đăng xuất qua RPC `AuthLogout` của hub do server quản lý (không còn TUI). |
| POST | `/api/agy/auth/login/start` | Mở terminal đăng nhập. Bị từ chối nếu đã đăng nhập. |
| POST | `/api/agy/auth/login/submit` | Body `{ "code": "..." }`. Ghi mã vào terminal đăng nhập. |
| POST | `/api/agy/auth/login/cancel` | Đóng terminal, phase `cancelled`. |
| POST | `/api/agy/verification/recheck` | Kiểm tra lại xác minh tài khoản sau khi người dùng mở `verificationUrl`. Trả `{ok, verified, verificationUrl, message}`. |
| POST | `/api/agy/sandbox/accounts/:id/verification/recheck` | Như trên nhưng cho đúng tài khoản agy sandbox `:id` (hub và trạng thái xác minh cô lập theo tài khoản). Event `agy:auth:update` / `GET .../auth/status` của tài khoản sandbox cũng mang `verificationUrl` / `verificationMessage` của chính nó. |

Trạng thái đăng nhập của tài khoản Main: khi đăng nhập qua RPC hub thì trả trạng thái đã phát gần nhất (không hỏi lại); khi đang có terminal đăng nhập thì lấy từ terminal. Luồng đăng nhập và các phase chi tiết nằm trong `AGENTS.md` mục 8.6l.

### 11.1. Tài khoản agy sandbox (`bwrap`, chỉ Linux)

Mỗi tài khoản sandbox chạy `agy` trong `bwrap` với HOME riêng (`<app_data_dir>/agy-sandboxes/<id>/home`, quyền `0700`); thư mục project vẫn đọc-ghi chung ở đúng đường dẫn. Id có dạng `sb-` + 12 ký tự hex. Tài khoản Main giữ nguyên các route ở trên. Chi tiết: `docs/handoff/8.31-agy-sandbox-bwrap.md`.

**DTO**

- `AgySandboxAvailability`: `{ "supported": bool, "bwrapPath": string, "reason": string }`. `supported` là `false` ngoài Linux hoặc khi không tìm thấy `bwrap` (`reason` ghi lý do tiếng Việt, gợi ý cài `bubblewrap`).
- `AgySandboxAccount`: `{ "id", "label", "email", "plan", "loggedIn", "hubRunning", "enabled", "shareGit", "shareSsh", "keyringReady" }`. `loggedIn` là `true` khi `email` không rỗng; `hubRunning` là hub riêng của tài khoản đang chạy. `enabled` hiện luôn `true` (chưa có route đổi).
  - `keyringReady`: `true` khi phiên D-Bus + keyring riêng của tài khoản đã sẵn sàng, tức hub lưu được token vào keyring (mặc định `false` khi chưa dựng được).
  - `shareGit`, `shareSsh`: cờ chia sẻ `~/.git-credentials`, `~/.config/git` và `~/.ssh` chỉ đọc vào sandbox (mặc định `false`); đổi qua `PATCH`.
  - Đã đối chiếu với `server/src/models.rs` và `server/src/api/agy_sandbox.rs::to_dto`. **Chưa kiểm chứng trên daemon đang chạy**: bản build lúc 12:58 (2026-12-26) chưa trả ba trường này; cần `make build-server` và `make restart-daemon` rồi chạy `test_agy_sandbox_parity.py` (xem `docs/handoff/8.31-agy-sandbox-bwrap.md` mục 11).
- `AgyAccountAuthEvent` (đáp của route auth sandbox và event socket sandbox): toàn bộ trường của `AgyAuthEvent` (mục 11 trên) kèm `accountId` (id sandbox).

**Route**

| Method | Path | Body | Ghi chú |
| :--- | :--- | :--- | :--- |
| GET | `/api/agy/sandbox` | — | `AgySandboxAvailability`. |
| GET | `/api/agy/sandbox/accounts` | — | `[AgySandboxAccount]`. |
| POST | `/api/agy/sandbox/accounts` | `{ "label" }` | Tạo tài khoản, thư mục HOME `0700`, gieo cấu hình MCP (`InheritFromMain`). Trả `AgySandboxAccount`. Nhãn rỗng, quá 60 ký tự hoặc có ký tự điều khiển: 400. Không có `bwrap`: 409. Lỗi giữa chừng thì xóa bản ghi và thư mục đã tạo. |
| PATCH | `/api/agy/sandbox/accounts/:id` | `{ "label"?, "shareGit"?, "shareSsh"? }` | Đổi nhãn và/hoặc cờ chia sẻ git/ssh (trường thiếu thì giữ nguyên; không có gì để đổi thì báo lỗi nhãn rỗng). Trả `AgySandboxAccount`. Không có: 404. Đã đối chiếu với `AgySandboxRenameRequest` và `merged_sharing`; chưa kiểm chứng trên daemon đang chạy (xem DTO ở trên). |
| DELETE | `/api/agy/sandbox/accounts/:id` | — | Trả `{ "ok": true }`. Đang có lượt chat của tài khoản chạy: 409. Thứ tự: dừng hub của tài khoản → xóa thư mục profile (chỉ trong `agy-sandboxes`, từ chối symlink) → xóa bản ghi và liên kết conversation. Không có: 404. |
| GET | `/api/agy/sandbox/accounts/:id/auth/status` | — | `AgyAccountAuthEvent`. |
| POST | `/api/agy/sandbox/accounts/:id/auth/login/start` | — | Mở terminal chạy `agy` trong sandbox của tài khoản (`sshSessionId` để attach như tài khoản Main). |
| POST | `/api/agy/sandbox/accounts/:id/auth/login/submit` | `{ "code" }` | Ghi mã vào terminal đăng nhập của tài khoản. |
| POST | `/api/agy/sandbox/accounts/:id/auth/login/cancel` | — | Đóng terminal, phase `cancelled`. |
| POST | `/api/agy/sandbox/accounts/:id/auth/logout` | — | Đăng xuất tài khoản sandbox. |

Lỗi nghiệp vụ của các route `auth/*` (id sai, tài khoản không có) trả HTTP 200 với `ok: false` và `error` trong `AgyAccountAuthEvent`; các route quản lý ở trên trả `{ "ok": false, "error" }` với mã HTTP 400/404/409/500.

**Socket.IO**

- `agy:auth:update` của tài khoản sandbox có thêm `accountId`: server phát trạng thái của mọi sandbox đã có trạng thái ngay khi client kết nối, và phát khi trạng thái của sandbox đó đổi. Event KHÔNG có `accountId` là tài khoản Main (client cũ bỏ qua trường lạ, nhưng không được coi event không có `accountId` là của sandbox).
- Các ack `agy:auth:status|check|start|submit|cancel|logout` và `accounts:status` chỉ điều khiển tài khoản Main. Điều khiển sandbox dùng HTTP ở trên, không có ack socket riêng.

**Conversation và chat**

- `GET /api/conversation/agy-account?id=<conversationId>` → `{ "conversationId", "accountId" }`; `accountId` là `null` khi conversation dùng Main.
- `PUT /api/conversation/agy-account` body `{ "conversationId", "accountId" }`: gắn tài khoản sandbox cho conversation; `accountId` rỗng/`null` thì gỡ (về Main). Đang có lượt chạy: 409. Tài khoản không có: 404; tài khoản đang tắt: 409; id sai định dạng: 400.
- `POST /api/chat/send` nhận thêm `agyAccountId` (tùy chọn, camelCase). Rỗng hoặc thiếu = Main. Chỉ có tác dụng khi tạo conversation mới; conversation đã có thì dùng tài khoản đã gắn trong DB (không đổi giữa chừng).
- Mọi `SessionSummary` (danh sách conversation) có `agyAccountId`: `sb-...` là tài khoản sandbox chứa conversation, rỗng là Main hoặc provider khác. Scanner gộp transcript của Main và mọi sandbox, nên cùng một `id` ở hai tài khoản vẫn là hai conversation tách bạch.

**Quota**

- `GET /api/quota/agy` (không có `accountId`) trả quota của tài khoản **Main**, như trước.
- `GET /api/quota/agy?accountId=<id>` trả quota của đúng tài khoản sandbox (đã nối; cache quota riêng theo tài khoản, chỉ đọc DB, không mở hub). `accountId` thiếu, rỗng hoặc `main` = Main. Id sai định dạng → `QuotaReport` có `error` tiếng Việt, `groups` rỗng. Id đúng định dạng nhưng không có tài khoản trong DB → `error` "Không tìm thấy tài khoản agy sandbox này". Mọi lỗi này trả HTTP 200 như các lỗi quota khác.

---

## 12. Đăng nhập Claude Code

REST trả `{ "ok", "accountId", "loggedIn", "email", "subscriptionType", "loginUrl", "error" }`. `accountId` là `sb-...` cho sandbox hoặc `""` cho Main. `loginUrl` là link Anthropic đang chờ mã xác thực và rỗng khi chưa có link. Lỗi nghiệp vụ trả HTTP 200 với `ok: false` và `error`.

Tất cả route và alias dưới đây nhận `?accountId=<id>`. POST cũng nhận trường tùy chọn `accountId` trong body JSON. Giá trị sandbox trong body ưu tiên hơn query. Thiếu, rỗng hay `main` ở cả hai nguồn chọn Main.

| Method | Path | Ghi chú |
| :--- | :--- | :--- |
| GET | `/api/claude/auth/status` | Trạng thái đăng nhập. |
| POST | `/api/claude/auth/logout` | Đăng xuất. |
| POST | `/api/claude/auth/login/start` | Alias: `/api/claude/auth/start`. |
| POST | `/api/claude/auth/login/submit` | Alias: `/api/claude/auth/submit`. Body `{ "code": "...", "accountId"? }`. Kết quả xác thực đi qua `claude:auth:update`. |
| POST | `/api/claude/auth/login/cancel` | Alias: `/api/claude/auth/cancel`. |

---

## 12b. Đăng nhập Codex

`CodexAuthEvent` gồm `{ "ok", "accountId", "phase", "loggedIn", "email", "planType", "loginUrl", "error" }`. `phase`: `idle | logged_out | waiting_login | logged_in | cancelled | failed`. Lỗi nghiệp vụ nằm trong `phase`/`error` với HTTP 200 (`ok: false` khi `phase` là `failed`). `loginUrl` là link ChatGPT đang chờ trình duyệt (rỗng nếu không có lần đăng nhập).

Các route và alias nhận `accountId` tùy chọn như mục 12. Phản hồi dùng `accountId: ""` cho Main và `sb-...` cho sandbox. `account/read` đọc trạng thái qua app-server của tài khoản đó. `account/login/start` trả link OAuth ChatGPT. Server chỉ cho phép một phiên đăng nhập Codex chờ callback `127.0.0.1:1455` giữa Main và các sandbox. Nếu tài khoản khác đang chờ, phản hồi có `ok: false` và `error`.

Notification `account/login/completed` đưa trạng thái của tài khoản vào `codex:auth:update`. Đăng nhập thành công kích hoạt làm mới model và quota. Đăng xuất xóa cache model và quota của tài khoản đã chọn.

| Method | Path | Ghi chú |
| :--- | :--- | :--- |
| GET | `/api/codex/auth/status` | Trạng thái, email và gói (`account/read`). |
| POST | `/api/codex/auth/login/start` | Alias: `/api/codex/auth/start`. Trả `loginUrl`. |
| POST | `/api/codex/auth/login/cancel` | Alias: `/api/codex/auth/cancel`. Gọi `account/login/cancel`. |
| POST | `/api/codex/auth/logout` | Gọi `account/logout`. Xóa model và quota Codex đã lưu. |

Model `codex:*` xuất hiện trong `GET /api/meta` (và `modelLabels`) chỉ khi đã đăng nhập. Id có dạng `codex:<model>-<mức suy luận>`, lấy từ `model/list` (mỗi mức suy luận trong `supportedReasoningEfforts` là một id; model ẩn bỏ qua). Danh sách cache 10 phút.

Công cụ `codex` được kiểm tra trong `GET /api/setup/status` (mục `tools`, nhóm `cli`) và chọn bằng `setup:select` / `POST /api/setup/select` cùng `agy` và `claude`. Codex không tự cài: hiển thị gợi ý `npm i -g @openai/codex`.

---

## 12c. Tài khoản sandbox Claude và Codex

Dùng cùng hợp đồng cho `<cli>` là `claude` hoặc `codex`. Sandbox cần Linux và `bwrap`. Mỗi tài khoản có HOME riêng và mã mới dạng `sb-` + 12 ký tự hex thường. Kiến trúc và trạng thái kiểm thử ở [mục 8.32](handoff/8.32-cli-sandbox-claude-codex.md).

- Phản hồi khả dụng gồm `{ supported, bwrapPath, reason }`. Ngoài Linux hoặc thiếu `bwrap`, `supported: false` và `reason` ghi lý do.
- `CliSandboxAccount` gồm `{ id, label, provider, createdAt, loggedIn, email, plan, shareGit, shareSsh, processRunning, supported }`. `provider` là `claude-cli` hoặc `codex`. `createdAt` là RFC 3339. `processRunning` cho biết có tiến trình CLI của tài khoản đó.

| Method | Path | Body | Phản hồi |
| :--- | :--- | :--- | :--- |
| GET | `/api/<cli>/sandbox` | — | Trạng thái khả dụng. |
| GET | `/api/<cli>/sandbox/accounts` | — | Mảng `CliSandboxAccount`. |
| POST | `/api/<cli>/sandbox/accounts` | `{ label }` | Tạo profile, gieo cấu hình mặc định và trả `CliSandboxAccount`. |
| PATCH | `/api/<cli>/sandbox/accounts/:id` | `{ label?, shareGit?, shareSsh? }` | Trả `CliSandboxAccount` sau khi cập nhật. Bỏ trường để giữ nguyên. Nhãn rỗng chỉ hợp lệ khi gửi cờ chia sẻ. |
| DELETE | `/api/<cli>/sandbox/accounts/:id` | — | `{ ok, id, provider, profileRemoved, transcriptsRemoved, message }`. Xóa liên kết DB và profile chứa transcript. Hai cờ là `false` nếu profile đã vắng trên đĩa. |

Nhãn có từ 1 đến 60 ký tự sau khi bỏ khoảng trắng hai đầu và không chứa ký tự điều khiển. Hai cờ chia sẻ mặc định tắt. Khi cờ thay đổi, tiến trình của tài khoản được dừng để áp dụng bind mới ở lần khởi chạy sau. Lỗi nghiệp vụ trả `{ ok: false, error }` với 400 cho đầu vào sai, 404 cho tài khoản không tồn tại, 409 khi tạo trên máy thiếu hỗ trợ, trùng nhãn trong cùng provider (so không phân biệt hoa thường), hoặc xóa/đổi cờ trong khi còn lượt chạy. Lỗi nội bộ trả 500.

Dùng các route `/api/<cli>/auth/*` với `accountId` để đăng nhập. Liên kết conversation dùng `/api/conversation/cli-account` (mục 9).

---

## 13. Khởi tạo server (setup)

`SetupStatus`: `{ "ok", "error", "completed", "selectedClis", "tools": [ToolStatus], "job": JobStatus | null, "ssh": SshStatus }`.

| Method | Path | Body | Ghi chú |
| :--- | :--- | :--- | :--- |
| GET | `/api/setup/status` | | Trạng thái công cụ và job cài. Mỗi `tools[]` có `id`, `installed`, `path`, `source` (`override` = người dùng chọn, `which` = dò bằng `which`, `dev` = bản build trong repo, rỗng = không có), `overridden` (đường dẫn người dùng đã lưu). `homeDir` là thư mục home của user chạy server. |
| POST | `/api/setup/install` | `{ "tool": "agy" \| "claude" }` | Cài trên **máy chạy server**. Chỉ hai tool này cài tự động; id khác bị từ chối (400). Một job tại một thời điểm, timeout 20 phút. |
| POST | `/api/setup/tool-path` | `{ "tool": "agy", "path": "/duong/dan/tuyet/doi" }` | Đặt đường dẫn công cụ khi `which` không tìm thấy (hoặc muốn dùng bản khác). `tool` là `id` trong `tools[]`. Đường dẫn phải tuyệt đối và là tệp thực thi (400 nếu sai). Chuỗi `path` rỗng = bỏ lựa chọn, dò lại bằng `which`. Lưu vào `app_settings` khóa `tool_path.<tên binary>`. Socket tương ứng: `setup:tool-path`. |
| POST | `/api/setup/select` | `{ "clis": ["agy", "claude"] }` | Lưu CLI đã chọn. Lỗi trả 400. |
| POST | `/api/setup/workspace` | `{ "path": "/duong/dan/tuyet/doi" }` | Lưu thư mục project. Không có mặc định: phải là đường dẫn tuyệt đối, không chứa `..`, tồn tại và là thư mục (400 nếu sai). Trạng thái trả `workspaceRoot` và `workspaceReady`. Việc quét project chỉ bắt đầu khi đã khởi tạo xong (`workspaceReady = true`); trước đó danh sách project và mọi API file trong thư mục project trả lỗi "Chưa khởi tạo thư mục project". `POST /api/setup/complete` từ chối nếu chưa có thư mục project. |
| POST | `/api/setup/complete` | | Đánh dấu hoàn tất wizard. Lỗi trả 500. |
| POST | `/api/setup/ssh/configure` | `{ "username" }` | Cấu hình SSH cho user. |
| POST | `/api/setup/ssh/auto` | | Sinh khóa, publish vào `authorized_keys`, thử đăng nhập. |
| POST | `/api/setup/ssh/verify` | `{ "publicKey" }` | Kiểm tra khóa đã dán có trong `authorized_keys` và đăng nhập được. |

Tiến trình đẩy qua socket `setup:update`. Các endpoint `ssh/*` vẫn còn nhưng wizard không dùng bước SSH nữa.

---

## 13b. Cài đặt hệ thống máy chủ (system-toggles)

Ba công tắc trên **Cài đặt → Máy chủ**, đặt ngay phía trên mục Quyền (`ServerSystemTogglesSection`, `lib/features/settings/presentation/server_system_toggles_section.dart`; repository `lib/features/settings/data/system_toggles_repository.dart`). Mã nguồn server: `server/src/api/system_toggles.rs`, route đăng ký trong `server/src/api/mod.rs`.

| Method | Path | Body | Ghi chú |
| :--- | :--- | :--- | :--- |
| GET | `/api/server/system-toggles` | | Trạng thái các mục và cờ mật khẩu sudo. HTTP `200` khi `ok: true`. HTTP `500` khi không đọc được trạng thái (`items` rỗng). |
| POST | `/api/server/system-toggles` | `{"id", "enabled", "password"?, "savePassword"?}` | Bật/tắt một mục. Xem phản hồi và mã HTTP bên dưới. |

**Body POST**

- `id` (bắt buộc): `screen_stream` | `uinput` | `wol`. Id khác trả HTTP `400`, `error` `Mục cài đặt không hợp lệ.`
- `enabled` (bắt buộc, bool): `true` để bật, `false` để tắt.
- `password` (tùy chọn): mật khẩu sudo. Chuỗi rỗng coi như không có. Server không ghi log mật khẩu; `Debug` của request che thành `[REDACTED]`.
- `savePassword` (tùy chọn, mặc định `false`): `true` thì khi thao tác thành công, mật khẩu được lưu vào dòng **"Máy này"** trong bảng `ssh_hosts`.

**Các mục hỗ trợ** (`items[].id`)

| id | Nền tảng | `requiresSudo` | `state` có thể gặp | Bật (`enabled: true`) / Tắt (`false`) |
| :--- | :--- | :--- | :--- | :--- |
| `screen_stream` | mọi nền tảng | `false` | `enabled`, `disabled` | Bật: khởi động chia sẻ màn hình. Tắt: dừng chia sẻ. Không cần sudo. |
| `uinput` | Linux | `true` | `ready`, `outdated`, `not_installed`, `unsupported` | Bật: cài dịch vụ `muop-wake` (mở khóa màn hình, cùng logic với `GET /api/screen/uinput-status`). Tắt: gỡ dịch vụ. |
| `wol` | Linux (cần cổng Ethernet NetworkManager đang hoạt động), macOS | `true` | `enabled`, `disabled`, `unsupported` | Linux: `nmcli con modify … 802-3-ethernet.wake-on-lan magic` (hoặc `ignore`) rồi `nmcli con up`. macOS: `pmset -a womp 1` (hoặc `0`). |

Mục `uinput` chỉ có trên Linux. Mục `wol` có trên Linux và macOS. Các nền tảng khác chỉ có `screen_stream`.

**Mật khẩu sudo dùng chung**

- Thứ tự chọn mật khẩu: `password` trong body → mật khẩu đã lưu của "Máy này" → không cần mật khẩu nếu server chạy bằng root hoặc `sudo -n true` thành công. Nếu cần mà không có mật khẩu, server không thực thi và trả `needsPassword: true`.
- Dùng chung kho mật khẩu với cập nhật OTA (`crate::update::apply`: `resolve_password_plan`, `load_local_sudo_password`, `save_local_sudo_password`). Lưu một lần, OTA và công tắc đều dùng. Flutter mở hộp thoại `showSshPasswordDialog(kind: 'sudo')` khi nhận `needsPassword`.
- Khi sudo báo sai mật khẩu và mật khẩu sai là mật khẩu đã lưu, server xóa mật khẩu đã lưu (`clear_local_sudo_password`) và trả `needsPassword: true`.
- Các thao tác sudo được xếp tuần tự bằng một khóa chung, nên GET không đọc bản mật khẩu cũ trong lúc POST đang lưu hoặc xóa.

**Phản hồi POST**

```json
{
  "ok": false,
  "needsPassword": true,
  "passwordKind": "sudo",
  "error": "Cần mật khẩu sudo để thay đổi cài đặt này.",
  "status": { "ok": true, "platform": "linux", "hasSavedSudoPassword": false, "needsSudoPassword": true, "items": [] }
}
```

| Trường | Khi nào có | Ghi chú |
| :--- | :--- | :--- |
| `ok` | luôn | `true` khi không có `error`. |
| `needsPassword` | chỉ khi cần mật khẩu | Luôn `true` khi có. HTTP vẫn `200`. |
| `passwordKind` | chỉ khi `needsPassword` | Luôn `"sudo"`. |
| `error` | khi thất bại | Tiếng Việt. Khi cần mật khẩu, nội dung là yêu cầu nhập mật khẩu sudo, hoặc thông báo sai mật khẩu (chứa `Mật khẩu không đúng`). |
| `status` | luôn | Snapshot đầy đủ như GET, đọc lại sau thao tác. |

Mã HTTP của POST:

- `200`: thành công, cần mật khẩu, hoặc lỗi thực thi của mục (ví dụ `Không bật được chia sẻ màn hình.`, hoặc lỗi `nmcli`/`pmset`/cài uinput). Khi lỗi, `ok: false`.
- `400`: JSON không hợp lệ (`Dữ liệu JSON không hợp lệ.`) hoặc `id` không hợp lệ.
- `403`: vai trò `viewer` (`Vai trò viewer không được phép thay đổi cài đặt hệ thống.`).
- `500`: không chạy được tác vụ nền, hoặc không đọc được `status` sau thao tác.

Flutter đối soát bằng GET sau mọi POST, kể cả khi lỗi, và không dựa vào event Socket.IO.

**Object `status`** (GET và trường `status` của POST)

```json
{
  "ok": true,
  "platform": "linux",
  "hasSavedSudoPassword": false,
  "needsSudoPassword": true,
  "items": [
    {
      "id": "uinput",
      "label": "Mở khóa màn hình từ xa (uinput)",
      "description": "…",
      "enabled": false,
      "supported": true,
      "requiresSudo": true,
      "state": "not_installed",
      "detail": "…"
    }
  ]
}
```

- `platform`: `linux` | `macos` | tên khác.
- `hasSavedSudoPassword`: đã lưu mật khẩu sudo trong "Máy này" (Flutter hiện nhãn `Đã lưu mật khẩu sudo`).
- `needsSudoPassword`: `true` khi không phải root và `sudo -n true` thất bại.
- `items[].enabled`: `screen_stream` là đang chia sẻ; `uinput` là `state == "ready"`; `wol` là cổng Ethernet có `magic` (Linux) hoặc `pmset womp 1` (macOS).
- `items[].supported = false`: Flutter khóa công tắc và hiện nhãn `Không hỗ trợ`.
- `items[].state`, `items[].detail`: trạng thái và mô tả ngắn bằng tiếng Việt. Khi `wol` không có cổng Ethernet đang hoạt động, `detail` ghi `Không tìm thấy kết nối mạng dây (Ethernet) đang hoạt động qua NetworkManager.`

---

## 14. Máy SSH

`SshHostDto`: `{ id, name, host, port, username, authType: "password" | "key" | "local", hasPassword, hasKey, builtin }`. Không trả mật khẩu hay private key.

"Máy này" (`builtin: true`) luôn có, đứng đầu danh sách. Sửa hoặc xóa trả 403.

| Method | Path | Body / Query | Ghi chú |
| :--- | :--- | :--- | :--- |
| GET | `/api/ssh/hosts` | | Trả **mảng** `SshHostDto`. |
| POST | `/api/ssh/hosts/save` | `SshHostSaveRequest` | `{ id, name, host, port, username, authType, password, privateKey }`. Để trống `password`/`privateKey` khi sửa = giữ nguyên. Trả `{ ok, id }`. Lỗi 400/500. |
| POST | `/api/ssh/hosts/delete` | `{ "id" }` | Trả `{ ok }`; 404 nếu không có. |
| POST | `/api/ssh/exec` | `{ hostId, command, timeoutSecs (mặc định 30s), password (tùy chọn), savePassword (tùy chọn) }` | Chạy lệnh một lần. Trả `SshExecResponse`: `{ ok, exitCode, stdout, stderr, error, needsPassword }`. `needsPassword: true` khi `ssh` hỏi mật khẩu mà server chưa có (`error` = "Máy yêu cầu mật khẩu") hoặc mật khẩu bị từ chối (`error` = "Sai mật khẩu"): app hỏi người dùng rồi gọi lại kèm `password`. `passwordKind` là `ssh`, hoặc `sudo` khi lệnh chạy trên "Máy này" cần mật khẩu sudo (mật khẩu đã lưu được dùng tự động cho `sudo`). `savePassword: true` lưu `password` vào máy trước khi chạy; nếu bị từ chối thì xóa khỏi DB. Máy này chạy `$SHELL -i -c`. Không tìm thấy máy 404. |
| GET | `/api/ssh/sessions` | | Trả **mảng** `SshSessionInfo`: `{ sessionId, hostId, hostName, startedAt }` (phiên terminal đang chạy). |

Lệnh chạy bằng binary `ssh` của hệ thống. Mật khẩu đi qua `SSH_ASKPASS` trong thư mục tạm 0700 (script chỉ in biến môi trường; không có mật khẩu thì đánh dấu `asked` và từ chối); key ghi vào file tạm 0600 rồi xóa. Trừ "Máy này" (chạy shell trực tiếp, không qua ssh). Máy kiểu `password` không cần có mật khẩu sẵn: `POST /api/ssh/hosts/save` vẫn nhận.

---

## 15. Language server và mã nguồn

Hỗ trợ Go (`gopls`), Dart (`dart language-server`), Rust (`rust-analyzer`).

### `GET /api/lsp/settings`

`{ "ok", "error", "languages": [ { language, label, configuredPath, detectedPath, effectivePath, source: "config" | "auto" | "none", available, note } ] }`.

### `POST /api/lsp/settings`

Body `{ "language": "go" | "dart" | "rust", "path": "..." }`. `path` rỗng = xóa cấu hình. `path` phải chạy thử được (`--version`), không thì `ok: false`. Phản hồi có `languages` mới.

### `GET /api/code/fold?path=<file>`

`{ "ok", "error", "language", "ranges" }`: vùng gấp của file.

### `GET /api/code/symbols?path=<file>`

`{ "ok", "error", "symbols" }`: danh sách hàm/ký hiệu. Dòng đếm từ 0.

### `GET /api/code/tokens?path=<file>`

Semantic tokens: `{ "ok", "error", "kinds": [...], "data": [dòng, cột, độ dài, chỉ số loại, ...] }`. Client giải mã bộ 4 số theo `kinds`.

### `POST /api/code/definition`

Body `CodeDefinitionRequest`: `{ "path", "line", "character" }` (đếm từ 0). Phản hồi `{ "ok", "error", "locations" }`.

### `POST /api/code/references`

Cùng body. Phản hồi `{ "ok", "error", "locations" }`, kể cả khai báo.

### `POST /api/code/hover`

Cùng body. Phản hồi `{ "ok", "error", "contents" }` (markdown từ LSP).

Lỗi LSP trả `{ "ok": false, "error" }` với HTTP 200. Kết quả rỗng khi LSP vừa khởi động được thử lại tối đa 4 lần.

---

## 16. Docker qua SSH

Mỗi máy SSH có tối đa một phiên Docker (kết nối `ssh -MNf` giữ sẵn). Đóng màn hình không ngắt phiên; chỉ `close` mới đóng.

`DockerSessionDto`: `{ sessionId, hostId, hostName, startedAt, connected, scannedAt, error, containers: [DockerContainerDto] }`. `DockerContainerDto`: `{ id, name, image, state, status, ports, project, service, created }`. Chỉ liệt kê container đang chạy, nhóm theo label compose.

`DockerSessionResponse`: `{ "ok", "error", "session" }`. `404` nghĩa là phiên đã kết thúc (client hiện nút "Mở phiên mới").

| Method | Path | Body | Ghi chú |
| :--- | :--- | :--- | :--- |
| GET | `/api/docker/sessions` | | Trả **mảng** `DockerSessionDto`. |
| POST | `/api/docker/sessions/open` | `{ "hostId" }` | Mở phiên cho máy, hoặc gắn vào phiên đang chạy. |
| POST | `/api/docker/sessions/scan` | `{ "sessionId" }` | Quét lại container. |
| POST | `/api/docker/sessions/action` | `{ "sessionId", "action": "stop" \| "restart", "containerIds": [...] }` | ID phải là hex 12–64 ký tự. Trả `{ ok, error }`. |
| POST | `/api/docker/sessions/close` | `{ "sessionId" }` | Kết thúc phiên, dọn master và thư mục tạm. |

Xem log container không dùng REST mà dùng socket `docker:logs:*` (mục 17).

---

## 17. Socket.IO

Namespace mặc định `/`, Socket.IO v4, WebSocket và polling. Ack là giá trị trả về của callback.

Ngay khi kết nối, server gửi: `retry:update`, `screen:status`, `setup:update`, `agy:auth:update`, `claude:auth:update`, `codex:auth:update`, và `quotas:update` (quota hiện tại). Client mới nên gọi `request-sessions`, `request-meta` ngay sau khi kết nối (và sau khi kết nối lại). Chi tiết một conversation KHÔNG đến qua kênh chung mà qua room (mục 17.5).

### 17.1. Client gửi (có ack)

| Event | Payload | Ack / phản hồi |
| :--- | :--- | :--- |
| `request-sessions` | | Server phát `sessions:list`. |
| `request-meta` | | Server phát `meta:update`. |
| `request-screen-status` | | Server phát `screen:status`, `screen:remote-info` và `desktop:policy`. |
| `screen:authorize-pointer` | | Ack `{ ok, policy?, error? }`. Xin cấp phép dùng chuột từ xa theo chính sách máy chủ (chặn `viewer` và máy cục bộ; xem mục 25.3). |
| `chat:send` | `ChatSendRequest` (như REST) | `ChatSendResponse`. |
| `chat:stop` | `{ "conversationId" }` | `{ "ok": true, "stopped": <bool> }`. |
| `conversation:watch` | `{ "conversationId", "viewId", "cursor"? }` | Ack `{ ok, rootId, viewId, mode, throughCursor, syncId, resetRequired?, reason?, error?, errorCode? }`. Vào room `conversation:<rootId>` rồi chốt cursor; tải dữ liệu bằng `GET /api/conversation/sync` (mục 17.5). |
| `conversation:unwatch` | `{ "conversationId", "viewId" }` | Ack `{ ok, viewId }`. Chỉ rời nếu khớp đăng ký hiện tại của socket; lệnh rời của đăng ký cũ không hủy đăng ký mới. |
| `conversation:head` | `{ "conversationId", "viewId" }` | Ack `{ ok, rootId, throughCursor }` của đăng ký hiện tại (chỉ đọc, dùng để biết còn thiếu thay đổi không). `ok: false` khi view không khớp hoặc hội thoại không còn. |
| `ssh:list` | | Mảng `SshSessionInfo`. |
| `ssh:open` | `{ "hostId", "cols", "rows" }` | `{ ok, sessionId, error }`. Socket tự join room `ssh:<sessionId>` trước khi PTY chạy. |
| `ssh:attach` | `{ "sessionId" }` | `{ ok, sessionId, hostName, buffer (base64), error, awaitingPassword, passwordWrong }`. Join room, nhận đầu ra đã đệm (256KB). `awaitingPassword: true` = phiên đang chờ mật khẩu, app phải hiện hộp thoại. |
| `ssh:password` | `{ "sessionId", "password", "savePassword" }` | `{ ok, error }`. Gửi mật khẩu trả lời prompt của `ssh` trên PTY. `savePassword: true` lưu vào máy (xóa lại nếu bị từ chối). Lỗi khi phiên không chờ mật khẩu. |
| `ssh:input` | `{ "sessionId", "data" (base64) }` | Không ack. |
| `ssh:resize` | `{ "sessionId", "cols", "rows" }` | Không ack. |
| `ssh:close` | `{ "sessionId" }` | Đóng phiên. |
| `docker:logs:open` | `{ "sessionId", "containerId", "tail" }` | `{ ok, streamId, error }`. Join room `docker-logs:<streamId>` trước. Tối đa 16 luồng. |
| `docker:logs:ping` | `{ "streamId" }` | Gọi mỗi 10 giây. Quá 30 giây không ping thì server dừng luồng. |
| `docker:logs:close` | `{ "streamId" }` | Dừng luồng ngay. |
| `agy:auth:status` | | `AgyAuthEvent`. |
| `agy:auth:check` | | `AgyAuthEvent`. |
| `agy:auth:start` | | `AgyAuthEvent`. |
| `agy:auth:submit` | `{ "code" }` | `AgyAuthEvent`. |
| `agy:auth:cancel` | | `AgyAuthEvent`. |
| `agy:auth:logout` | | `AgyAuthEvent`. |
| `accounts:status` | | `AgyAuthEvent`. |
| `claude:auth:status`, `claude:auth:start`, `claude:auth:cancel`, `claude:auth:logout` | `{ accountId? }` | `ClaudeAuthEvent` kèm `accountId`. |
| `claude:auth:submit` | `{ code, accountId? }` | `ClaudeAuthEvent` kèm `accountId`. |
| `codex:auth:status`, `codex:auth:start`, `codex:auth:cancel`, `codex:auth:logout` | `{ accountId? }` | `CodexAuthEvent` (mục 12b). |
| `setup:status` | | `SetupStatus`. |
| `setup:tool-path` | `{ tool, path }` | `SetupStatus` (ack). Cùng quy tắc với `POST /api/setup/tool-path`. |
| `setup:workspace` | `{ path }` | `SetupStatus` (ack). Cùng quy tắc với `POST /api/setup/workspace`. |
| `setup:install` | `{ "tool" }` | `SetupStatus`. |
| `setup:select` | `{ "clis": [...] }` | `SetupStatus`. |
| `setup:complete` | | `SetupStatus`. |
| `setup:ssh:configure` | `{ "username" }` | `SetupStatus`. |
| `setup:ssh:auto` | | `SetupStatus`. |
| `setup:ssh:verify` | `{ "publicKey" }` | `SetupStatus`. |
| `explore:watch` | `{ "path": "/duong/dan/tuyet/doi" }` | Ack `{ ok, room, error }`. Socket vào room `explore:<khóa>` và bắt đầu theo dõi thư mục nếu là người xem đầu tiên. Khóa là đường dẫn tương đối so với thư mục project (`muop-agent`, `muop-agent/lib`; gốc là `.`), hoặc đường dẫn tuyệt đối nếu nằm ngoài project. Chỉ theo dõi nội dung trực tiếp của thư mục. Đường dẫn không phải thư mục tuyệt đối, có `..`, hoặc không tồn tại thì `ok: false`. |
| `explore:unwatch` | `{ "room" }` | Ack `{ ok, room, error }`. Socket rời room; room không còn ai xem thì dừng watcher. Socket ngắt kết nối cũng được gỡ khỏi mọi room tự động. |

### 17.2. Server phát

| Event | Khi nào | Payload |
| :--- | :--- | :--- |
| `sessions:list` | Sau `request-sessions` | `{ "sessions": [SessionSummary] }`. |
| `meta:update` | Sau `request-meta` | `MetaPayload` (mục 1). |
| `session:summary` | Conversation thay đổi (phát chung cho sidebar) | `SessionSummary` (không có `steps`, `filesTouched`, `pendingPlans` đầy đủ; chỉ số đếm). Không bao giờ mang chi tiết bước. |
| `conversation:stream` | Lượt đang chạy của conversation (chỉ vào room `conversation:<rootId>`) | `{ rootId, turnId, streamSeq, stream: ChatTurnStreamState }`. `streamSeq` tăng ngặt trong một server; `turnId` = `stream.startedAt`. Tối đa một gói mỗi 120 ms mỗi lượt, gói cuối chốt `isRunning: false`. |
| `conversation:update` | Bước/trạng thái của conversation đổi (chỉ vào room `conversation:<rootId>`) | `{ rootId, fromCursor, toCursor, upserts: [AgentStep], removedStepIds, session? }`. `session` (metadata, không có `steps`) chỉ ở gói cuối của một đợt. Áp dụng khi `fromCursor` bằng cursor hiện có. |
| `session:removed` | Conversation bị xóa khỏi đĩa | `{ "id" }`. |
| `projects:update` | Danh sách project thay đổi | Mảng `ProjectWorkspace`. |
| `quotas:update` | Khi kết nối hoặc cập nhật quota | `QuotaSnapshot` cho Main. Event riêng cho Claude/Codex sandbox chứa `{ accountId, provider, claude: QuotaReport }` hoặc `{ accountId, provider, codex: QuotaReport }`. `provider` lần lượt là `claude` hoặc `codex`. |
| `codex:auth:update` | Khi kết nối và khi trạng thái đổi | `CodexAuthEvent` (mục 12b), gồm `accountId` (`""` cho Main). Khi kết nối gửi Main và các sandbox đã có trạng thái. |
| `schedule:update` | Khi kết nối và mỗi lần lịch hẹn giờ đổi | Mảng `ScheduledSendDto` (xem `POST /api/chat/schedule`), sớm nhất trước. |
| `schedule:result` | Khi máy chủ gửi xong một tin hẹn giờ | `{ id, conversationId, ok, error }`. |
| `retry:decision:update` | Khi kết nối và mỗi lần quyết định chờ xác nhận đổi (auto retry tắt, lượt bị giới hạn) | Mảng `RetryDecisionDto`: `conversationId`, `provider`, `reason` (lỗi gốc), `attempt`, `maxAttempts`, `createdAt` (RFC3339). Lưu trong SQLite nên còn sau khi khởi động lại. |
| `retry:update` | Khi kết nối và mỗi lần lịch tự gửi lại đổi | Mảng `PendingRetryDto`: `conversationId`, `provider`, `reason`, `retryAt` (RFC3339 UTC), `attempt`, `maxAttempts`, `waitSource` (`quota`/`message`/`interval`), `waitDetail`, `resetAt` (RFC3339, chỉ khi `quota`). |
| `ai-question:answered` | Sau khi trả lời câu hỏi AI | `AIQuestion` đã trả lời. |
| `pm:event` | Sau khi ghi sự kiện điều phối PM | `{ parentConversationId, event }` (mục 6b). |
| `screen:status` | Khi kết nối, sau `request-screen-status`, khi trạng thái quay màn hình đổi | Trạng thái quay màn hình (có `viewerUrl` là trang xem trên web app khi đang bật). |
| `screen:input-blocked` | Khi socket từ xa gửi sự kiện con trỏ trong `screen:input` nhưng bị chính sách chuột chặn (tối đa 1 lần/giây mỗi socket) | `{ "policy": "deny" \| "confirm", "error": "<thông báo tiếng Việt>" }` (mục 25.3). |
| `desktop:policy` | Sau `request-screen-status` và broadcast toàn namespace `/` khi `POST /api/desktop/policy` lưu thành công | `{ "policy": "allow" \| "confirm" \| "deny", "pointerEventsLast10Min": <int> }` (mục 25.2). |
| `setup:update` | Khi kết nối và khi tiến trình cài đổi | `SetupStatus`, kèm `job.log` 300 dòng cuối. |
| `update:status` | Khi kết nối và mỗi khi cấu hình, trạng thái hoặc tiến độ cập nhật OTA đổi | `UpdateStatus` (mục 26.1). |
| `agy:auth:update` | Khi kết nối và khi trạng thái đăng nhập agy đổi (chỉ phát khi nội dung đổi) | `AgyAuthEvent`. |
| `claude:auth:update` | Khi kết nối và khi trạng thái đổi | `ClaudeAuthEvent` gồm các trường của REST mục 12 và thêm `phase` (`idle`, `logged_out`, `waiting_code`, `verifying`, `logged_in`, `failed`, `cancelled`, `expired`). `accountId` là `""` cho Main, `sb-...` cho sandbox. Khi kết nối gửi Main và các sandbox đã có trạng thái. |
| `ssh:data` | Đầu ra terminal SSH | `{ sessionId, data (base64) }`, phát vào room `ssh:<sessionId>`. |
| `ssh:closed` | Phiên terminal kết thúc | `{ sessionId, exitCode }`. |
| `ssh:password:request` | Prompt mật khẩu trên PTY cần người dùng nhập (ssh chưa có mật khẩu lưu, hoặc sudo trên "Máy này") | `{ sessionId, hostId, hostName, wrong, kind }`. `kind`: `ssh` \| `sudo`. `wrong: true` = lần trước bị từ chối. Phát vào room `ssh:<sessionId>`. |
| `docker:logs:data` | Có dòng log mới | `{ streamId, lines: [...] }`, gom theo lô 150ms hoặc 80 dòng. |
| `docker:logs:end` | Luồng log kết thúc | `{ streamId, exitCode }`. |
| `explore:update` | Nội dung thư mục đang xem đổi (tạo, xóa, đổi tên, sửa file trực tiếp trong thư mục). Gom trong 300ms, chỉ phát vào room của thư mục đó | `{ room, path }`: `path` là đường dẫn tuyệt đối đã giải symlink. Client nạp lại thư mục đó. |

### 17.3. Lưu ý

- Socket.IO tách mảng cấp cao nhất của một event thành nhiều đối số. Vì vậy `sessions:list` được bọc trong object; `projects:update` vẫn là mảng, client đọc mọi đối số để ghép lại.
- `chat:send` trả ack như `POST /api/chat/send` (mục 3). Tiến độ của lượt là `conversation:stream` trong room; trạng thái lượt đang chạy tại thời điểm vào room nằm trong trang cuối của `GET /api/conversation/sync` (trường `stream`), không suy ra từ gói stream đã nhận trước đó.
- Phiên terminal SSH và Docker tồn tại độc lập với client. Thoát màn hình chỉ tách khỏi phiên; mở lại bằng `ssh:list` và `ssh:attach`.
- Phiên SSH không được dùng (input/attach) quá 6 giờ thì tự đóng.
- Explorer (`explore:*`): thư mục chỉ được theo dõi khi có ít nhất một socket đang xem. Hai UI xem hai thư mục khác nhau nhận sự kiện của đúng thư mục mình xem. Watcher dùng `notify` (inotify), không đệ quy.

### 17.4. Màn hình máy chủ (khung JPEG, không RTSP)

Trình duyệt không phát được RTSP nên luồng màn hình dùng JPEG qua HTTP, chạy được trên web, desktop và mobile. Server chụp (PipeWire + GStreamer trên Linux, ffmpeg trên macOS), hạ về 720p và mã hoá từng khung JPEG (chất lượng 60, tối đa 10 khung/giây). Khung giống hệt khung trước (màn hình tĩnh) bị bỏ, nên không tốn băng thông.

Bật và tắt từ icon khay hệ thống (Linux) hoặc menu bar (macOS); có thể tự bật khi khởi động. Lần bật đầu có thể cần xác nhận chia sẻ màn hình qua xdg-desktop-portal.

**`GET /api/screen/frame?after=<seq>&wait=<ms>`** (long-poll, `wait` mặc định 2500, tối đa 10000):

- `200` với body `image/jpeg` và header `X-Frame-Seq: <seq>`: khung có `seq > after`. Client gửi lại `after=<seq>` cho khung kế tiếp.
- `204`: hết thời gian đợi, không có khung mới (màn hình tĩnh, hoặc luồng đang tắt).

Trạng thái đến qua `screen:status` (khi kết nối, sau `request-screen-status`, khi đổi):

```json
{ "streaming": true, "starting": false, "error": "", "height": 720, "fps": 10, "viewerUrl": "http://192.168.1.10:8788/" }
```

`viewerUrl` trỏ tới bản web (cổng `MUOP_WEB_PORT`, mặc định 8788), nơi màn hình được xem trực tiếp.

#### Quay riêng một cửa sổ (`source: "window"`)

Ngoài cả màn hình (`source: "monitor"`, mặc định) có thể quay đúng một cửa sổ app, kể cả khi cửa sổ bị che. `screen:status` thêm `source` và `activeWindow` (`{id, title, app}`); `width`/`height` là kích thước cửa sổ (đổi khi cửa sổ đổi cỡ, server dựng lại luồng sau khi yên 400 ms). Chuột chuẩn hoá `[0,1]` được ánh xạ theo khung cửa sổ.

| Route / sự kiện | Mô tả |
| :--- | :--- |
| `GET /api/screen/windows` | `{ok, windows[{id,title,app,pid,x,y,w,h,focused,minimized}], activeWindow}`. Lỗi: `{ok:false, error, needsExtension}`; `needsExtension` khi máy Linux chưa chạy tiện ích GNOME `muop-windows@muop.vn` (`error` có lệnh bật). |
| `POST /api/screen/select` | `{windowId}` quay riêng cửa sổ; `{index}` quay lại màn hình. Phản hồi `{ok, error, status}`. |
| `POST /api/screen/start` | Thêm `windowId` (như `select`). |
| `GET /api/screen/displays` | Chỉ macOS. `{ok, displays[{index,name,width,height,granted,active}]}`: danh sách màn hình quay được, `granted` là đã được cấp. Chọn ở menu bar của máy chủ (mục "📺 Chọn màn hình quay"). |
| `POST /api/screen/displays` | Chỉ macOS. `{granted:[index...]}` đặt các màn được cấp (tối thiểu một). Màn đang quay không còn được cấp thì chuyển sang màn được cấp đầu tiên. Phản hồi `{ok, status}` hoặc `{ok:false, error, status}`. App Flutter không gọi route này; `select {index}` tới màn chưa được cấp bị từ chối. |
| socket `screen:windows` (ack) | Như `GET /api/screen/windows`. Hỏi một lần khi mở bộ chọn, không polling. |
| socket `screen:select-window` `{id}` (ack) | Như `select` với `windowId`. Vai trò `viewer` bị từ chối. |
| MCP | `screen_windows`; `screen_select` và `screen_start` nhận `windowId`. |

Cửa sổ đóng: luồng dừng, `streaming: false`, `error: "Cửa sổ đã đóng"`, `source` vẫn là `window` (để UI hiện nút quay lại); chọn `index` hoặc bật lại để quay màn hình.

- **Linux (GNOME Shell)**: tiện ích `muop-windows@muop.vn` (`packaging/gnome-extension/`, cài bằng `make install-gnome-extension` hoặc gói deb; Wayland cần đăng nhập lại để nạp) xuất D-Bus `vn.muop.WindowBridge` (`ListWindows`, `Activate`, `ActivateIfNeeded`, tín hiệu `WindowClosed`, `WindowResized`, thuộc tính `Version` = 2). Khung hình từ `org.gnome.Mutter.ScreenCast.RecordWindow` (PipeWire), cắt đúng khung cửa sổ (bỏ bóng đổ); chuột và phím qua phiên `org.gnome.Mutter.RemoteDesktop` liên kết, không có hộp thoại portal. Không có RemoteDesktop thì chỉ xem.
- **macOS**: gói cài đặt phải chứa helper Swift `muop-agent-capture` (`macos/capture/main.swift`, ScreenCaptureKit, macOS 12.3+) trong bundle `vn.muop.agent-server`, dùng chung quyền Ghi màn hình. Có thể chọn cửa sổ khi chưa bắt đầu chia sẻ màn hình. Giao thức helper và mã thoát: xem đầu `server/src/screen/window/mac.rs`.

#### Đánh thức và khôi phục luồng (mục 8.35)

| Route | Mô tả |
| :--- | :--- |
| `POST /api/screen/resume` | Khôi phục luồng quay sau khi máy dậy từ sleep/suspend. Idempotent, không cần body. Phản hồi `{ok, resumed, error, status}`: `resumed: true` khi vừa khôi phục; `ok: true, resumed: false` khi không muốn stream hoặc luồng đang chạy; `ok: false` kèm `error` khi thất bại. Khi thiếu hoặc sai restore token, `error` là `Cần duyệt lại chia sẻ màn hình trên máy chủ`, server không mở hộp thoại portal. Linux: server tự gọi khi nhận `PrepareForSleep(false)`. macOS: menu bar gọi khi `didWake`. |
| `POST /api/screen/wake-display` | Đánh thức màn hình khi máy còn thức nhưng màn đã tắt. Linux: thử trước Mutter `PowerSaveMode=0` qua D-Bus (không cần phiên điều khiển, mỗi đường tối đa 2 s), rồi thử dịch chuột 1 px qua kênh điều khiển như đường bổ sung. `ok: true` nếu một trong hai đường thành công; khi đó `error` rỗng, kể cả khi phần input đã hỏng. Chỉ khi cả hai thất bại mới trả `ok: false`, `error` ghép cả hai lỗi: `Không thể đánh thức màn hình. Mutter PowerSaveMode: <lỗi>. Dịch chuột: <lỗi>.` Nếu input báo phiên điều khiển đã chết (`Invalid session`), `status.controlAvailable` thành `false` và `status.controlError` = `Phiên điều khiển đã hết hạn, hãy bật lại điều khiển trên máy chủ`; server KHÔNG tự mở lại hộp thoại chia sẻ. macOS: `caffeinate -u -t 5`. Phản hồi `{ok, error, status}`. Không mở khóa màn hình. |

#### Đánh thức máy từ xa (Wake-on-LAN, mục 8.35)

**`GET /api/wake/info`**: liệt kê card mạng thật của máy chủ. Phản hồi `{ok, platform, hostname, nics[{name, mac, ip, broadcast, wolHint, kind, macIsPrivate}], error}`. Khi lỗi nặng thì HTTP `500` và `ok: false`, `error` có nội dung. Trên macOS, nếu `pmset` hoặc `networksetup` lỗi thì vẫn `ok: true` và `error` ghi cảnh báo. `wolHint` là `enabled` | `disabled` | `unknown`; Wi-Fi luôn là `unknown`. `kind` là `ethernet` | `wifi` | `unknown` (Linux: có thư mục `wireless`; macOS: tên cổng `networksetup`). `macIsPrivate` là `true` khi MAC trong `ifconfig` khác MAC phần cứng (Wi-Fi riêng tư trên macOS); Linux luôn `false`. Trên macOS, `mac` là MAC phần cứng từ `networksetup` khi tìm thấy cổng khớp, nếu không thì giữ MAC từ `ifconfig` và `kind: unknown`. Các giao diện ảo (`lo`, `docker*`, `veth*`, `br-*`, `virbr*`, `wt*`) và NIC không có IPv4 bị loại. Linux đọc `/sys/class/net/<nic>/device/power/wakeup`; macOS đọc dòng `womp` của `pmset -g`.

**`POST /api/wake`**: gửi magic packet 102 byte (UDP broadcast). Body `{"mac": "<mac>", "broadcast"?: "<ip>", "port"?: <số>}`. Không có `broadcast` thì gửi tới `255.255.255.255` và broadcast của từng subnet LAN; không có `port` thì gửi tới cổng `9` và `7`. Phản hồi `{ok, sent[{target, port}], error}`. HTTP `400` khi JSON sai hoặc MAC không hợp lệ (`error` tiếng Việt, ví dụ `Địa chỉ MAC không hợp lệ`); HTTP `500` khi lỗi gửi UDP. Broadcast chỉ tới máy cùng subnet L2 và chỉ đánh thức máy đã bật WoL (xem ràng buộc trong mục 8.35).

Ai gọi: app Flutter gửi qua một máy muop-agent khác đang kết nối cùng LAN, hoặc gửi UDP trực tiếp trên app native. Web không có máy trung gian thì không gọi được.

---

#### Mở khóa màn hình từ máy khác

Chỉ dùng cho thiết bị từ xa được phép điều khiển. Không gửi mật khẩu vào log. Dùng kết nối mã hóa vì Socket.IO qua HTTP không bảo mật nội dung.

1. Trạng thái khóa màn hình được server theo dõi theo thời gian thực và phát trong `ScreenStatus.screenLocked` (sự kiện `screen:status` và `GET /api/screen/status`; Linux nghe tín hiệu D-Bus `org.gnome.ScreenSaver.ActiveChanged` + đồng bộ `LockedHint`, macOS đọc `CGSSessionScreenIsLocked`). App chỉ hiển thị nút mở khóa khi đang kết nối từ thiết bị khác và `screenLocked == true`.
2. Gọi `screen:unlock-check` với `{}`, chờ ack `{ok, error}`. Trên GNOME Linux, sau khi xác nhận phiên bị khóa, bước này kiểm tra và đánh thức màn hình bằng Shift qua dịch vụ uinput cô lập (`muop-wake`, socket `/run/muop-wake-<uid>.sock`), kiểm tra hoặc bật màn hình qua Mutter, rồi xác nhận lại trạng thái khóa (không phụ thuộc phiên RemoteDesktop Portal). Khi thiếu dịch vụ uinput, helper bản cũ, hết giờ hoặc máy chủ đã mở khóa, trả `ok: false` và không gửi mã.
3. Khi được phép, gửi một lần `screen:secret-input` với `{events}` gồm phím đánh thức, ký tự và Enter. Trên Linux, server chuyển đổi và xác thực toàn bộ lô phím trước (chỉ chấp nhận ký tự ASCII in được và phím điều khiển cơ bản, không cho phép `Ctrl`/`Alt`/`Meta`/`F*`), mở một phiên bàn phím ảo uinput qua `muop-wake`, kiểm tra lại trạng thái khóa sau phím đánh thức và trước `Enter`, rồi đóng thiết bị và chờ tối đa 4 giây cho hệ điều hành xác nhận mở khóa. Trên macOS giữ nguyên kênh trợ năng tạm. Chỉ coi là thành công khi ack có cả `ok: true` và `unlocked: true`. Khi lỗi, ack có `ok: false` và `error`. Trường `status` mô tả luồng quay.
4. Đối soát `GET /api/screen/status` sau thao tác. Không suy ra đã mở khóa dựa trên trạng thái stream. Không tự gửi lại mã khi mất ack.

**`GET /api/screen/uinput-status`**: kiểm tra trạng thái cài đặt dịch vụ uinput mở khóa màn hình trên máy chủ Linux (chỉ đọc tệp/socket, không phát phím giả) và trả về lệnh bash cài đặt. Phản hồi `{ok, supported, state, socketPath, installCommand, detail}`, với `state` ∈ `"ready" | "outdated" | "not_installed" | "unsupported"`. Trên máy chạy từ kho mã nguồn, `installCommand` trỏ tới `bash <đường dẫn>/packaging/gnome-wake/install.sh`; trên máy cài qua `.deb`/OTA không có kho nguồn, trả `muop-agent-server install-uinput` (lệnh CLI tự chứa mã nguồn nhúng sẵn, yêu cầu người dùng tự nhập mật khẩu `sudo`).

### 17.5. Giao thức room hội thoại (`conversation:*`, protocol 2)

Mỗi ChatView một socket đăng ký một room `conversation:<rootId>`. Dữ liệu chi tiết (bước, stream, lịch, retry, quyết định, sự kiện PM) CHỈ đến socket đã vào đúng room; `session:summary` / `sessions:list` (sidebar) vẫn phát chung và không mang bước. Chat trắng (chưa có ID) không vào room nào và nhận 0 sự kiện chi tiết. Mã nguồn: `server/src/socket/mod.rs` (`register_conversation`), `server/src/conversation_sync.rs`. Kiểm chứng: `python3 -I server/scripts/test_conversation_sync.py` (server cô lập), `test/conversation_protocol_test.dart` (payload chụp từ server thật).

**Luồng mở / nối lại (client):**

1. Gắn listener `conversation:update`, `conversation:stream` TRƯỚC khi watch; tạm giữ gói đến trước khi xong.
2. `conversation:watch {conversationId, viewId, cursor?}`. `conversationId` có thể là id con/thành viên; server chuẩn hóa về `rootId` (chuỗi bàn giao, subagent PM). Server vào room TRƯỚC khi chốt cursor, nên gói phát sinh trong lúc tải không bị mất. Không có cursor, hoặc cursor không hợp lệ: `mode: "latest"` (100 bước cuối). Cursor hợp lệ: `mode: "delta"` (mọi thay đổi sau cursor đến `throughCursor`).
3. `GET /api/conversation/sync?syncId=<syncId>[&pageToken=<token>]`, lặp theo `nextPageToken` tới khi `hasMore: false`. Mỗi trang tối đa 100 mục (`upserts` + `removedStepIds`). Trang cuối mang `session` (metadata không có `steps`) và `stream` (trạng thái lượt tại mốc; `null` nếu không có lượt chạy). Phản hồi trang: `{ ok, rootId, mode, throughCursor, upserts, removedStepIds, hasMore, nextPageToken?, session?, stream? }`. `syncId` sống 10 phút, tối đa 128 phiên; `pageToken` là offset (bội của 100), không đoán được.
4. Áp dụng `upserts`/`removedStepIds` theo `stepId`; chỉ tiến cursor tới `throughCursor` sau khi áp dụng trọn các trang. Xả gói `conversation:update` đã giữ: gói có `fromCursor` bằng cursor hiện có thì áp dụng, gói trùng/cũ bỏ, gói thiếu (`fromCursor` lệch) thì bù lại từ mốc liên tục cuối (watch lại với cursor đó).
5. `conversation:head` xác nhận `throughCursor` hiện tại sau khi xả bộ đệm; còn thiếu thì lấy tiếp.
6. Vào room xong server gửi riêng cho socket đó `retry:update`, `retry:decision:update`, `schedule:update` (đã lọc theo root, mảng có thể rỗng) để đối soát kể cả khi không có bước mới.

**Cursor.** `<generation>:<rev>`: `generation` (uuid) theo root, `rev` tăng một đơn vị mỗi lần commit thay đổi. Lưu bền trong `~/.local/share/muop-agent/conversation-sync.db`, nên còn hiệu lực sau khi server restart (kể cả `kill -9`). Cursor khác thế hệ, không parse được, hoặc `rev` vượt hiện tại → ack `{ ok: true, mode: "latest", resetRequired: true, reason }` (đã lấy trang cuối; client thay toàn bộ bước bằng kết quả). Mỗi lần chỉ có một watch cho một socket: watch mới thay watch cũ; ack của watch cũ trả `ok: false` ("Đăng ký hội thoại đã hết hiệu lực") và không để lại room thừa.

**`stepId`.** `<memberId>:<ordinal 20 chữ số>:<createdAt>`, ổn định khi nội dung/trạng thái/toolCalls đổi (cùng ID trong trang cuối, delta, sự kiện); `stepIndex` chỉ để hiển thị, có thể trùng hoặc lùi (agy). Bước người dùng gửi qua `POST /api/chat/send` mang `clientMessageId` khi khớp được sổ gửi.

**Kết quả công cụ agy.** Khi bước `GENERIC` của model có tiêu đề thời gian agy, `content` chỉ chứa phần kết quả. Giờ bắt đầu nằm ở `createdAt`. Đối tượng `agyResult` có thể chứa `completedAt` (RFC 3339), `duration` (chuỗi của CLI, ví dụ `10s`) và `toolUseId` (khớp `toolCalls[].toolUseId` trên bước gọi). Các trường con đều tùy chọn. Cặp bước vẫn có hai `stepId` riêng để đồng bộ và phân trang. Chỉ gộp khi có đúng một lệnh và một kết quả cùng mã trong lượt đang xem. Khi thiếu lệnh gọi, giữ bản ghi kết quả để ghép sau khi tải thêm. Actions chỉ liệt kê lệnh gọi và hiển thị kết quả trong chi tiết của lệnh đó.

**Mã lỗi** (`errorCode`): `not_found` (không tồn tại/đã ẩn/đã xóa: client đóng đăng ký), `pending` (hội thoại vừa tạo: lượt đang chạy nhưng transcript chưa ghi xuống đĩa nên chưa đọc được; client thử lại watch theo khoảng ngắn, hết lượt thì báo lỗi có nút thử lại, KHÔNG đóng hội thoại; chỉ trả khi `not_found` xảy ra lúc có lượt đang chạy cho đúng id), `sync_expired` (syncId hết hạn hoặc không có: watch lại từ mốc đã áp dụng), `invalid_page` (pageToken sai), `sync_failed` (chỉ mục chưa đọc đủ, thử lại). Xóa conversation: server gỡ room và phát `session:removed {id}`.

**Ngoài phạm vi đã kiểm chứng tự động:** thứ tự nhiều thành viên chuỗi bàn giao, subagent PM nhiều tầng; xem mục 8.28 của `AGENTS.md`.

## 20. SFTP trên máy SSH đã lưu

Mở từ nút **SFTP** trong danh sách máy SSH. Mỗi máy từ xa có tối đa một phiên: một kết nối ControlMaster (`ssh -MNf`) giữ socket trong thư mục tạm 0700, mỗi thao tác là một lệnh batch `sftp -b -` qua socket đó. "Máy này" (máy chạy server, mục mặc định) không qua ssh: thao tác trực tiếp trên hệ thống file với quyền user của server, nên app khác kết nối tới server này dùng được mà không cần sshd. Phiên đóng khi không dùng quá 6 giờ hoặc khi gọi `close`.

Mật khẩu dùng cùng luồng với "Chạy lệnh": mật khẩu đã lưu được dùng trước. Thiếu hoặc sai thì trả `needsPassword: true` (`passwordWrong: true` khi bị từ chối) để app hỏi rồi gọi lại `open` kèm `password`/`savePassword`. Mật khẩu sai khi đã lưu thì server xóa mật khẩu đã lưu.

Mọi phản hồi là HTTP 200 với `ok`, `error` và các cờ: `needsPassword`, `passwordWrong`, `exists` (đích đã có khi tải lên không ghi đè), `sessionGone` (phiên đã mất, cần `open` lại). Đường dẫn phải tuyệt đối; tên có khoảng trắng, dấu nháy, gạch chéo ngược được xử lý.

| Method | Path | Body | Phản hồi |
| :--- | :--- | :--- | :--- |
| POST | `/api/sftp/open` | `{ hostId, password, savePassword }` | `{ ok, error, needsPassword, passwordWrong, session: { sessionId, hostId, hostName, home, startedAt } }` |
| POST | `/api/sftp/local` | `{}` | Như `open` nhưng mở phiên "Máy này" (không cần biết `hostId`). Đây là đường duy nhất để app truy cập file của máy server (duyệt, tải xuống từ khung chat, cây project). |
| POST | `/api/sftp/close` | `{ sessionId }` | `{ ok }` |
| POST | `/api/sftp/list` | `{ sessionId, path }` | `{ ok, path, entries: [{ name, path, isDir, isLink, size, modified, mode, modifiedUnix }] }`. Thư mục trước, rồi theo tên. `modifiedUnix` là giây unix, chỉ có với "Máy này" (`null` với máy SSH, vì `ls` không cho năm chính xác). |
| POST | `/api/sftp/op` | `{ sessionId, action: "mkdir" \| "rename" \| "delete", path, target, isDir }` | `{ ok }`. `rename` cần `target`; `delete` với `isDir: true` xóa cả cây (tối đa 5000 mục). |
| POST | `/api/sftp/upload` | `{ sessionId, path, dataBase64, overwrite }` | `{ ok }`. Tối đa 50 MB. Không ghi đè khi `overwrite` = false (trả `exists`). |
| POST | `/api/sftp/read` | `{ sessionId, path }` | `{ ok, content, binary, size }`. Tối đa 1 MB; file nhị phân trả `binary: true` và `content` rỗng. |
| POST | `/api/sftp/download/prepare` | `{ sessionId, paths[] }` | `{ ok, downloadId, name, size }`. Một file thì `name` là tên file; nhiều mục hoặc thư mục thì đóng thành zip (`name` là `muop-download.zip`, hoặc `<tên>.zip` khi chọn đúng một thư mục). Tối đa 5000 mục, 1 GB. Liên kết hết hạn sau 15 phút. |
| GET | `/api/sftp/download/{downloadId}` | | Nội dung file dạng stream (`application/octet-stream`, `Content-Disposition` có tên UTF-8). 404 khi hết hạn. Liên kết tải lại được trong thời gian hạn. |

Đóng gói zip không nén (stored), không có zip64; liên kết mềm bên trong thư mục bị bỏ qua. Các endpoint trên không có xác thực (LAN tin cậy), giống phần còn lại của server.

Lúc khởi động, server thoát các kết nối ControlMaster còn sót (thư mục `muop-sftp-sess-*` trong thư mục tạm) và xóa thư mục đó.

## 21. Job kiểm tra (verify) cho MCP

Route mới, phục vụ tool MCP `verify_*` của máy này. Lỗi nghiệp vụ nằm trong JSON `{ok:false, error}`, HTTP 200. Lệnh chạy không do client truyền vào: máy chủ suy ra từ manifest của project và từ chối nếu manifest khác git HEAD.

- `POST /api/verify/start` `{projectPath}` → `{ok, jobId, steps:[{stage, dir, command, state, exitCode}]}`.
- `GET /api/verify/status?id=<jobId>` → `{ok, jobId, state: running|passed|failed|cancelled, steps, startedAt, finishedAt, logTail}`. `logTail` là 200 dòng cuối.
- `POST /api/verify/cancel` `{id}` → `{ok, cancelled, state}`.

MCP (`muop-agent-server mcp`, stdio) là lớp bọc các route này cho Claude CLI; xem AGENTS.md mục 8.6u.

## 22. Zalo Bot (webhook nhóm)

Cấu hình trong Cài đặt → Zalo Bot. Token và secret lưu trong `app_settings` (SQLite, file 0600). Tài liệu Zalo: `https://docs.zaloplatforms.com/docs/BOT/webhook`.

- `GET /api/zalobot/state` → `{ok, error, hasToken, tokenHint, url, model, secret, webhookEndpoint, registeredUrl, verification, workspaceRoot, users:[{userId, displayName, messageCount, lastSeen, allowed}], groups:[{chatId, folderPath, conversationId}]}. `users` là danh sách phẳng khử trùng theo id (chat riêng có cùng id với tin nhắn của người đó), không lồng theo chat. `bot` là `{id, displayName, accountName}` lấy từ `getMe` lần làm mới gần nhất, hoặc `null` khi chưa có. `GET` không gọi Zalo. Token không trả ra, chỉ có 4 ký tự cuối.
- `POST /api/zalobot/config` `{token, url, model}`: token rỗng = giữ token đã lưu. URL phải `https://`. Model rỗng = `claude-cli:claude-sonnet-5-5`.
- `POST /api/zalobot/bot/refresh` (không có body): gọi `getMe` (`https://bot-api.zaloplatforms.com/bot<TOKEN>/getMe`) bằng token đã lưu, lưu `bot`. Thành công trả state với `ok: true`. Token sai hoặc Zalo lỗi trả 400/502 kèm `ok: false`, `error`. Lưu token mới sẽ xóa `bot` cũ.
- `POST /api/zalobot/webhook/set` `{url, secret}`: gọi `setWebhook` tới `<url>/api/zalobot/webhook` với `secret_token` (8..256 ký tự). URL và secret chỉ được lưu khi Zalo nhận yêu cầu.
- `POST /api/zalobot/users/allow` `{userId, allowed}`: bật/tắt quyền tương tác của người dùng Zalo (áp dụng cho mọi chat riêng của họ, lưu ở `zalo_user_permissions`). Chỉ người đã nhắn tin mới có dòng để bật (`404` nếu chưa). Thay cho `/api/zalobot/select` cũ (đã bỏ).
- `POST /api/zalobot/webhook`: endpoint Zalo gọi. Sai header `X-Bot-Api-Secret-Token` → 403 `{message: "Unauthorized"}`; đúng → 200 `{message: "Success"}` ngay, xử lý ở nền.

Lệnh trong chat riêng (không chạy lượt chat):
- Lệnh rút gọn: `/d` = `/dir`, `/s` chọn, `/l` liệt kê, `/m` model, `/n` = `/next`, `/p` = `/prev`, `/h` trợ giúp. Dạng đầy đủ `/select`, `/list`, `/help` vẫn nhận. `/start` đã bỏ, thay bằng `/dir`.
- `/dir`: liệt kê các thư mục project trực tiếp trong thư mục project đã chọn trên máy chủ, đánh số từ 1 (bỏ thư mục ẩn và thư mục `ZaloBot_*`). Mỗi tin tối đa 10 mục; còn lại xem bằng `/next` và `/prev`.
- `/s <số | tên>`: chọn project cho các lượt sau. Số theo danh sách của `/dir` gần nhất; tên khớp không phân biệt hoa thường. Đổi sang project khác thì cuộc trò chuyện bắt đầu mới trong thư mục đó. Nếu danh sách gần nhất là `/l` thì số chọn cuộc trò chuyện (xem dưới); tên luôn chọn project.
- `/l`: liệt kê cuộc trò chuyện hiển thị của project đang chọn (hoặc `ZaloBot_<id>` khi chưa chọn), mới nhất trước, đánh số từ 1, tối đa 30, mỗi tin 10 mục. Chỉ liệt kê root của chuỗi (thành viên bị ẩn). Đánh dấu cuộc đang chọn. Lưu danh sách vào `zalo_groups.conversation_list` và đặt `last_list_kind = conversation`.
- `/s <số>` sau `/l`: chọn cuộc trò chuyện đó cho tin tiếp theo. Từ `/l` không chọn được bằng tên.
- `/new`: xóa cuộc trò chuyện đang chọn; tin tiếp theo mở cuộc trò chuyện mới trong thư mục hiện tại.
- `/m` (`/model`): liệt kê nhóm model (mỗi nhóm một dòng, không kể mức suy nghĩ; nhóm đang dùng được đánh dấu). `/s <số>` sau `/m` mở danh sách mức suy nghĩ của nhóm đó (`last_list_kind = model_effort`); `/s <số>` tiếp theo lưu model `id-mức` cho các lượt sau (ghi cấu hình `zalobot.model`). Model không có mức suy nghĩ được lưu ngay ở bước đầu.
- `/next` (`/n`), `/prev` (`/p`): chuyển trang của danh sách gần nhất (`/dir`, `/l`, `/m`, hoặc danh sách mức suy nghĩ). Số hiển thị là số thứ tự trong toàn bộ danh sách, nên `/s <số>` không đổi theo trang. Trang lưu ở `zalo_groups.list_page`; lập danh sách mới thì về trang 1. Đã ở trang đầu/cuối thì báo kèm danh sách trang đó.
- `/h`: danh sách lệnh, cuối cùng là thư mục đang chọn và cuộc trò chuyện đang chọn (tiêu đề; chưa có thì ghi chú tin tiếp theo sẽ tạo mới).
- Tin thường khi conversation đang chọn khác provider với model cấu hình: KHÔNG bị chặn. Lượt đi qua `handoff::send_routed` (mục 23.1): bàn giao sang thành viên của provider đó trong cùng chuỗi, câu trả lời vẫn về đúng cuộc trò chuyện Zalo. `/s` chọn model khác provider cũng không khóa cuộc trò chuyện.
- Khi nhóm đang có lượt chạy, `/new`, `/s` đổi conversation hoặc đổi project bị từ chối bằng thông báo bận (lượt đang chạy sẽ ghi đè conversation khi kết thúc).

Chưa chọn project thì lượt làm việc trong `ZaloBot_<id>`. Mỗi câu trả lời có dạng `[Tên Project]` / nội dung / `@Tên model - Mức suy nghĩ`.

Quy tắc xử lý (cũ, chỉ áp dụng cho nội dung): chỉ tin nhóm (`chat_type: GROUP`) từ user không phải bot. Nhóm mới tạo thư mục `<project>/ZaloBot_<chat_id>`. Mọi user gửi tin được ghi vào danh sách; chỉ user được chọn có prompt được chạy, các user khác bỏ qua. Conversation của nhóm được ghi khi lượt đầu tiên kết thúc. Lượt chạy trong lúc nhóm đang bận: tin mới bị từ chối bằng thông báo trong nhóm. Kết quả gửi lại nhóm qua `sendMessage` với `parse_mode: html` (xem `zalobot/html.rs`; markdown của agent được đổi sang thẻ `b`/`i`/`h4`/`div`, không dùng màu và code/`a`/`br`), tách thành nhiều tin khi dài hơn 1900 ký tự.

<a id="23-bàn-giao-khi-đổi-provider-trong-cùng-conversation"></a>

## 23. Bàn giao khi đổi provider hoặc tài khoản trong conversation

App dùng `POST /api/chat/handoff` khi đổi CLI hoặc tài khoản. Server cũng định tuyến lượt `chat/send` vào luồng bàn giao khi cần. Đổi model trong cùng provider và tài khoản có thể tiếp tục conversation đang hoạt động.

- `POST /api/chat/handoff` nhận `{ conversationId, prompt, projectPath, model, agentName, images, clientMessageId, agyAccountId?, accountId? }` và trả `{ ok, conversationId, projectPath, source, error }`. `conversationId` là id để app mở hội thoại. Khi bàn giao trong chuỗi, app tiếp tục hiển thị root. Lỗi trả HTTP 400 với `error` tiếng Việt.
- Claude/Codex chọn tài khoản đích bằng `accountId` (alias `cliAccountId`), rồi hậu tố `@<id>` của model. agy ưu tiên `agyAccountId`, sau đó dùng cùng thứ tự. `main` chọn tài khoản chính, `sb-...` chọn sandbox. Nếu bỏ qua cả hai cách chỉ định, giữ tài khoản nguồn khi cùng provider và dùng Main khi khác provider.
- Khóa liên kết của sandbox có dạng `agy@<id>`, `claude-cli@<id>` hoặc `codex@<id>`. Lần đầu tới khóa đích, tạo conversation với prompt kèm ngữ cảnh nguồn đã rút gọn theo ngân sách (`build_handoff_prompt`).
- Các lần sau: tiếp tục đúng conversation đích đã liên kết, chỉ kèm các bước mới của nguồn kể từ mốc `src_synced_step` (`build_delta_prompt`).
- Liên kết lưu trong bảng `local_handoffs(src_conversation_id, target_provider, target_conversation_id, src_synced_step)`. Mỗi lần bàn giao tạo hai dòng (nguồn → đích và đích → nguồn); mỗi chiều có mốc riêng.
- Chờ conversation đích: lượt được gắn mã `handoff:<mã app>`; `TurnCtx::register` báo conversation id khi lộ ra (`chat::handoff::on_conversation_known`), tối đa 60 giây.

Đã kiểm chứng (2026-12-18, máy thật): Claude → agy tạo conversation mới, lịch sử đích chỉ có prompt gốc (ngữ cảnh đã lọc) và câu trả lời; agy → Claude đi vào conversation Claude đã liên kết; hai dòng liên kết đều được ghi đúng mốc.

### 23.1. Chuỗi conversation (thread): chỉ hiện root, lượt tiếp diễn bên trong

Bàn giao tạo một **chuỗi** trên bảng `conversation_threads(conversation_id, thread_id, provider, is_active, created_at)`:

- **Root** (`conversation_id == thread_id`) là conversation người dùng mở khi bắt đầu. Đây là conversation duy nhất hiện trong danh sách; các thành viên khác bị ẩn khỏi `GET /api/sessions`, `sessions:list` và `session:summary` của chính chúng.
- **Thành viên đang hoạt động** (`is_active`) là conversation nhận lượt gửi tiếp theo. Liên kết bàn giao gần nhất quyết định thành viên này (`updated_at`, hòa thì `src_synced_step` lớn hơn thắng).
- Mọi lượt gửi tới conversation thuộc chuỗi (`chat/send`, `chat:send`, lịch hẹn giờ, gửi lại khi bị giới hạn) đi qua `handoff::send_routed`:
  - Cùng provider với thành viên đang hoạt động: gửi thẳng vào thành viên đó.
  - Khác provider: bàn giao từ thành viên đang hoạt động sang thành viên của provider mới (tái dùng liên kết có sẵn, chỉ kèm delta), rồi đặt thành viên mới làm đang hoạt động.
  - Response luôn trả `conversationId` là **root** và `source` là provider của root, nên giao diện không đổi conversation.
- **Chi tiết root** (`GET /api/session`, `conversation:update`, `GET /api/conversation/sync`) gộp steps của mọi thành viên theo `createdAt`. Lượt đang chạy trên thành viên được phát dưới id của root (`conversation:stream` có `rootId`; `GET /api/streams` giữ `activeStreams`), nên nút Dừng gửi id root vẫn dừng đúng lượt (`stop_chat_turn` dừng mọi thành viên của chuỗi).
- **Dựng chuỗi cũ**: khi bảng `conversation_threads` còn trống, lúc khởi động (`chat::thread::backfill`) các cặp `local_handoffs` được gom thành chuỗi. Root là conversation tạo sớm nhất; thành viên đang hoạt động theo liên kết gần nhất.

Giới hạn:
- Phân trang lịch sử của chuỗi dùng `before_at` (xem mục `/api/session/steps`) và đọc đủ lịch sử của mọi thành viên. Chi tiết (`GET /api/session`) vẫn chỉ gộp phần đuôi của mỗi thành viên (khoảng 100–150 bước); phần cũ hơn được tải khi cuộn lên.
- Chia sẻ (`/api/session/share`) vẫn chỉ đọc steps của root, chưa gộp thành viên.
- Hàng đợi tin nhắn (`steer`/`followUp`) chưa đi qua chuỗi.
- Tệp thay đổi, token và lanes của root chỉ tính theo root, không cộng thành viên.

## Ghi chú

- Server là nguồn dữ liệu duy nhất cho client. Client không đọc file hệ thống trực tiếp.
- Các endpoint đọc transcript Claude và agy dùng `spawn_blocking` để không chặn event loop.
- Danh sách route được khai báo trong `server/src/api/mod.rs`. Kiểm tra lại file này khi thêm route.


## 24. Telegram Bot (webhook chat riêng)

Cấu hình trong Cài đặt → Telegram Bot. Token và secret lưu trong `app_settings` (SQLite, file 0600). Tài liệu Telegram: `https://core.telegram.org/bots/api` (setWebhook, Update/Message, sendMessage với `parse_mode: HTML`).

- `GET /api/telegram/state` → `{ok, error, hasToken, tokenHint, bot:{id, firstName, username}|null, url, model, secret, webhookEndpoint, registeredUrl, verification, workspaceRoot, users:[{userId, username, displayName, allowed, messageCount, lastSeen, conversationId, projectDir}]}`. Token không trả ra, chỉ có 4 ký tự cuối.
- `POST /api/telegram/config` `{token, url, model}`: token rỗng = giữ token đã lưu. URL phải `https://`. Model rỗng = `claude-cli:claude-sonnet-5-5`.
- `POST /api/telegram/bot/refresh` (không có body): gọi `getMe` bằng BOT_TOKEN đã lưu và lưu `bot` (`id`, `first_name`, `username`). `GET /api/telegram/state` trả `bot` từ cache, không gọi Telegram. Lưu token mới xóa `bot` cũ. Token sai hoặc Telegram lỗi trả 400/502 kèm `ok: false`, `error`.
- `POST /api/telegram/webhook/set` `{url, secret}`: gọi `getMe` (lưu `bot`), `setWebhook` tới `<url>/api/telegram/webhook` với `secret_token` (1..256 ký tự, chỉ `A-Z a-z 0-9 _ -`, `allowed_updates: ["message", "callback_query"]`), rồi `getWebhookInfo` để kiểm tra. URL và secret chỉ được lưu khi Telegram nhận yêu cầu; `verification.ok` là `false` nếu Telegram báo lỗi gọi webhook (`hint` chứa lỗi gần nhất).
- `POST /api/telegram/users/allow` `{userId, allowed}`: bật hoặc tắt quyền tương tác của người dùng. Chỉ người đã nhắn tin với bot mới có dòng để bật (`404` nếu chưa). Đây là điều khiển duy nhất quyết định ai có prompt được chạy.
- `GET /api/telegram/events?limit=` → sự kiện webhook gần đây kèm kết quả xử lý (để gỡ lỗi).
- `POST /api/telegram/webhook`: endpoint Telegram gọi. Sai header `X-Telegram-Bot-Api-Secret-Token` → 403; đúng → 200 `{ok: true}` ngay, xử lý ở nền.

Quy tắc xử lý:
- Chỉ chat riêng (`chat.type == "private"`). Tin nhóm, supergroup, channel bị bỏ qua hoàn toàn (không ghi người dùng, không chạy lượt). Tin từ bot và cập nhật không phải `message` cũng bị bỏ qua.
- Mọi người nhắn tin đều được ghi vào `telegram_users` (đếm tin, tên). Người chưa được cho phép không nhận phản hồi nào (giống Zalo Bot); admin bật quyền trong UI.
- Mỗi người được phép có trạng thái riêng: `conversation_id`, `project_dir`, danh sách `/dir`, `/l`, `/m`, trang hiện tại. Chưa chọn project thì làm việc trong `TelegramBot_<id>` của thư mục project đã chọn trên máy chủ.
- Lệnh (cùng cú pháp với Zalo Bot, xem mục 22): `/dir` (`/d`), `/s` (`/select`), `/l` (`/list`), `/m` (`/model`), `/new`, `/next` (`/n`), `/prev` (`/p`), `/help` (`/h`). `/start` (lệnh đầu tiên Telegram gửi) hiện trợ giúp như `/help`. Hàm chọn theo số/tên và danh sách model dùng chung với Zalo Bot.
- Lượt chat dùng `handoff::send_routed` như Zalo, nên đổi provider trong lệnh `/s` vẫn đi qua chuỗi conversation. Lượt chờ tác vụ nền không gửi câu trả lời trung gian; kết quả cuối được gửi khi tác vụ xong (xem mục 8.18 trong `AGENTS.md`).
- Khi chat đang bận, tin mới bị từ chối bằng thông báo "đang xử lý tin trước", và lệnh đổi conversation/project cũng bị chặn.
- Kết quả gửi bằng `sendMessage` với `parse_mode: HTML`. Tập thẻ dùng: `b`, `i`, `s`, `code`, `pre`, `blockquote`; chỉ escape `& < >`. Markdown của agent được đổi sang các thẻ này. Khối code không bị cắt đôi giữa hai tin; tin dài được tách theo đơn vị (dòng hoặc khối) để không vượt 4096 ký tự.
- Mỗi câu trả lời có dạng `[Tên Project]` / nội dung / `@Tên model - Mức suy nghĩ` (dòng cuối nghiêng).
- **Nút bấm (inline keyboard)**: `/dir`, `/l`, `/m` và danh sách mức suy nghĩ hiện mỗi mục là một nút, có hàng `◀️ Trước | n/N | Sau ▶️` khi nhiều hơn 10 mục, và hàng menu (`📂 Project (<project>)`, `💬 Trò chuyện (<cuộc trò chuyện>)`, `🤖 Model (<model>)`, `🆕 Mới`, `🏠 Home` về `/h`; mục trong ngoặc rút gọn tối đa 10 ký tự). Menu nằm dưới `/h` và các tin danh sách (câu trả lời của agent không kèm nút). Tin danh sách chỉ ghi tiêu đề (`📂 Danh sách project`), các mục nằm trong nút bấm. Bấm nút gửi `callback_query` (`callback_data` ≤ 64 byte): `go:<dir|list|model|new|help>` là menu của tin danh sách hoặc `/h`; `nw:<...>` là menu của câu trả lời cũ (trước khi bỏ menu khỏi câu trả lời), vẫn được xử lý; `s:<kind>:<số>` và `pg:<kind>:<n|p>` chọn mục hoặc đổi trang. **Quy tắc sửa tại chỗ (2026-12-19)**: nút `go:`, `s:`, `pg:` chỉ SỬA tin chứa nút bằng `editMessageText` khi tin đó là tin bot gửi gần nhất của chat (`telegram_users.last_bot_message_id`, ghi ở mọi `sendMessage` của bot). Nếu sau tin menu đã có tin bot khác (ví dụ câu trả lời của agent), bấm nút sẽ GỬI tin mới ở cuối chat (tin menu cũ vẫn còn nguyên); tin mới này trở thành tin gần nhất, nên bấm tiếp trên nó sẽ sửa tại chỗ. Tin người dùng gửi không tính là tin bot. Server luôn gọi `answerCallbackQuery` để tắt vòng quay. Nút của danh sách cũ (`kind` khác `last_list_kind`) bị từ chối kèm thông báo "Danh sách đã cũ". Người chưa được cho phép bấm nút không có phản hồi. Lệnh gõ tay vẫn dùng được. **Webhook đã đăng ký trước đây chỉ nhận `message`: bấm "Đặt webhook" lại trong Cài đặt → Telegram Bot để Telegram gửi `callback_query`.**
- Lượt bị gián đoạn khi server khởi động lại được nhận lại qua `telegram_pending_replies` và gửi kết quả vào đúng chat, giống Zalo.
- Gửi "đang nhập" (`sendChatAction` với `typing`) một lần khi nhận prompt.

**Tin "Đang xử lý…" (2026-12-19, `telegram/progress.rs`)**: khi lượt được nhận, server gửi NGAY tin "⏳ Đang xử lý… (cập nhật HH:MM)" (nếu gửi lỗi do mạng thì thử lại mỗi 5 giây cho đến khi được) và ghi `message_id` vào `telegram_pending_replies.placeholder_message_id`. Cứ mỗi 60 giây, nếu lượt còn chạy, tin đó được `editMessageText` thành 3000 ký tự cuối của văn bản đang stream (`active_streams` theo chuỗi), dòng "⏳ Đang xử lý… (cập nhật HH:MM)" nằm CUỐI tin. Khi lượt kết thúc, tin được sửa thành câu trả lời (phần đầu), các phần còn lại gửi tin mới; **không kèm nút bấm**. Lượt bị dừng sửa thành "⏹ Đã dừng lượt xử lý."; lỗi sửa thành thông báo lỗi. Cập nhật và kết quả cuối dùng cùng một khóa nên không ghi đè nhau. Sửa tin tạm lỗi thì gửi kết quả như tin mới.

**Ảnh đính kèm (2026-12-19)**: tin riêng có `photo` (lấy phần tử cuối, kích thước lớn nhất) hoặc `document` có MIME `image/*` được tải qua `getFile` và `GET https://api.telegram.org/file/bot<TOKEN>/<file_path>` (tối đa 20 MB, kiểm `file_size` trước khi tải), rồi gửi vào lượt chat như ảnh đính kèm. Chữ của tin là `caption`; không có chữ thì server dùng câu mặc định "Hãy mô tả các ảnh đính kèm.". Sticker, video và tệp không phải ảnh không được xử lý (chỉ ghi nhận người dùng). Tải ảnh lỗi thì báo lỗi vào chat và không chạy lượt.

**Câu hỏi của AI (2026-12-19, `telegram/question.rs`)**: khi Claude gọi AskUserQuestion (`claude_channel::set_pending` → `question::on_claude_asked`) hoặc agy kết thúc lượt bằng ASK_QUESTION (`chat/finish.rs` → `question::open`), server đóng tin stream hiện tại (giữ phần đã stream, thêm dòng "⏸ Đang chờ bạn trả lời câu hỏi bên dưới.") rồi gửi tin câu hỏi MỚI có nút đáp án (`callback_data` `aq:<id>:<câu>:<đáp án>`, tối đa 8 đáp án mỗi câu, nhãn tối đa 40 ký tự). Người dùng bấm nút hoặc gõ đáp án: với nhiều câu thì mỗi dòng `- <câu hỏi>: <đáp án>`, với một câu thì cả tin là đáp án. Khi đủ đáp án, tin câu hỏi thành "✅ Đã trả lời" và không còn nút. Claude nhận đáp án theo định dạng `Trả lời câu hỏi:` ngay trong lượt đang chạy, rồi mở tin stream MỚI cho phần tiếp theo. agy: đáp án là lượt mới trong cùng conversation, tin stream của lượt đó là tin tiếp theo. Chỉ có một câu hỏi mở cho mỗi chat (bảng `telegram_questions`). Tin văn bản khi đang có câu hỏi mà không khớp đáp án thì bot nhắc trả lời. Hạn chế: chỉ chọn một đáp án cho mỗi câu; ảnh gửi khi đang có câu hỏi không được coi là đáp án; phần văn bản đóng đoạn lấy từ bản stream gần nhất (có thể cũ tới 60 giây vì tin stream cập nhật mỗi phút); chưa kiểm chứng việc trả lời sau khi server khởi động lại.

- **Đồng bộ menu lệnh slash (`getMyCommands`, `setMyCommands`, `deleteMyCommands`, `getChatMenuButton`, `setChatMenuButton`)**: sau khi lưu cấu hình (`POST /api/telegram/config`, `POST /api/telegram/webhook/set`, `POST /api/telegram/bot/refresh`) và sau khi server khởi động, server chạy nền đồng bộ 8 lệnh chính (`help`, `dir`, `list`, `model`, `new`, `select`, `next`, `prev`) ở scope mặc định (bỏ qua khi chưa có `BOT_TOKEN`; xóa các scope mức bot ưu tiên cao hơn như `all_private_chats`, `all_group_chats`, `all_chat_administrators` nếu còn lệnh cũ để không đè danh sách chuẩn; đọc `getMyCommands` trước, chỉ gọi `setMyCommands` khi khác hoặc `deleteMyCommands` khi danh sách mong muốn rỗng; bảo đảm nút Menu là `commands`).

Chưa làm: xử lý video, sticker và tệp không phải ảnh (chỉ ghi người dùng); chat nhóm.

---

## 25. Điều khiển desktop (`/api/desktop/*`)

API điều khiển desktop qua AT-SPI trên Linux hoặc Accessibility trên macOS. Agent MCP và bảng Hybrid trong Flutter dùng chung API này. Nguồn: `server/src/api/desktop.rs`, `server/src/desktop/`, kiểm tra chính sách chuột thống nhất tại `server/src/api/screen.rs`, `server/src/screen/mod.rs` và `server/src/socket/mod.rs`.

### 25.1. Quy tắc phân quyền, giới hạn và mã lỗi

- **Mở cho ứng dụng Flutter (LAN / Reverse Tunnel) & chặn `viewer` ghi:** `/api/desktop/*` được gắn trong `api::router()` (`server/src/api/mod.rs`) thay vì `local_admin_router()`, để ứng dụng Flutter kết nối qua LAN hoặc Reverse Tunnel gọi trực tiếp. Middleware `guard` (`check_access` trong `server/src/api/desktop.rs`) kiểm tra `ProxyActorContext` **trước** khi đọc JSON:
  - Mọi yêu cầu ghi (`method != GET`, gồm toàn bộ route `POST /api/desktop/*`) từ vai trò `viewer` bị chặn ngay bằng HTTP `403` `{"ok": false, "error": "Vai trò viewer không được phép điều khiển desktop."}`.
  - Vai trò `viewer` vẫn được phép gọi các route chỉ đọc (`GET /api/desktop/status`, `GET /api/desktop/apps`, `GET /api/desktop/policy`).
  - Riêng `POST /api/screen/input` vẫn giữ quy tắc **chỉ loopback (MCP)** và chặn kết nối từ xa lẫn Reverse Tunnel Proxy (`via_proxy == true`) với HTTP `403`.
- **Linux và macOS:** Linux cần bus phiên D-Bus. macOS trả `session: "macos"`, `capabilities: ["axui"]` và cần cấp Trợ năng cho **Muop Agents Server** trong phiên đăng nhập. `/a11y/enable` trên macOS mở Cài đặt để người dùng cấp quyền. Tải lại `/status` để kiểm tra.
- **Điều khiển trên macOS:** `apps`, `tree`, `find`, `act`, `text` sử dụng Accessibility. Tùy phần tử, hỗ trợ `press`, `toggle`, `increment`, `decrement` và đọc/ghi ô văn bản. Chế độ này không phát sự kiện chuột/bàn phím toàn hệ thống và không đặt focus. App có thể tự đổi focus khi thực hiện một hành động. Mã `ref` macOS có hạn 5 phút, tải lại cửa sổ hoặc cây nếu đã hết hạn.
- **Thời hạn (timeout):** mọi route `/api/desktop/*` có hạn chung `12` giây; riêng `POST /api/desktop/dialog` có hạn `timeoutSecs + 5` giây (`timeoutSecs` hợp lệ `1..=120`, mặc định `60`). Ở tầng dưới: mỗi thao tác AT-SPI tối đa `10` giây và mỗi lời gọi D-Bus `3` giây; `launch`/`open` tối đa `15` giây; `notify` tối đa `5` giây; `media` tối đa `6` giây.
- **Bảo vệ dữ liệu nhạy cảm & phạm vi:**
  - Trường mật khẩu bị ẩn `text`/`value` trong `tree`/`find`/`act.after`. Linux chặn đọc và vẫn cho phép ghi. macOS chặn cả đọc và ghi.
  - Không có endpoint chạy lệnh shell tùy ý, quản lý cửa sổ (di chuyển/đổi kích thước/đóng), hay đọc/ghi clipboard.
  - Trên Linux, mã tham chiếu `ref` là `base64url` không đệm của `<busName>|<objectPath>` (tối đa `4096` ký tự), chỉ hợp lệ trong phiên hiện tại.
- **Mã lỗi HTTP:**
  - `403` `{"ok": false, "error": "Vai trò viewer không được phép điều khiển desktop."}`: vai trò `viewer` gọi route ghi (`POST /api/desktop/*`).
  - `200` `{"ok": false, "error": "<thông báo tiếng Việt>"}`: mọi lỗi nghiệp vụ và dữ liệu (JSON thiếu/sai trường — không phản chiếu đầu vào, query sai, chưa hỗ trợ HĐH, quá hạn, `ref` sai hoặc phần tử đã đóng, hành động không hỗ trợ, chặn đọc mật khẩu, thiếu `zenity`/`gio`/`notify-send`, lỗi D-Bus).

### 25.2. Danh sách route `/api/desktop/*`

#### `GET /api/desktop/status`

Trạng thái điều khiển desktop, danh sách công cụ/dịch vụ sẵn có, chính sách chuột và số lần dùng chuột trong 10 phút gần nhất.

```json
{
  "ok": true,
  "supported": true,
  "session": "wayland",
  "a11yEnabled": true,
  "capabilities": ["zenity", "gio", "notify-send", "atspi"],
  "pointerEventsLast10Min": 0,
  "pointerPolicy": "confirm",
  "hints": [
    "Nếu cây rỗng, gọi desk_status với enableA11y=true rồi mở lại ứng dụng.",
    "Trên Wayland, bounds có thể tính theo cửa sổ. Kiểm tra bounds.space."
  ]
}
```

- `session`: `"wayland" | "x11" | "other"` (đọc từ `XDG_SESSION_TYPE`).
- `capabilities`: tập con của `["zenity", "gio", "notify-send", "atspi", "mpris"]` (`"mpris"` chỉ có khi đang có ít nhất một trình phát MPRIS).
- `pointerEventsLast10Min`: đếm số lượt dùng chuột được phép trong 10 phút gần nhất (cả `POST /api/screen/input` nguồn `"mcp"` lẫn `POST /api/screen/authorize-pointer` / `screen:authorize-pointer` nguồn `"remote"`; lưu trong RAM, không công khai `reason`).
- `pointerPolicy`: `"confirm" | "deny" | "allow"` (mặc định `"confirm"`).

#### `POST /api/desktop/a11y/enable`

Bật cờ trợ năng `org.a11y.Status.IsEnabled = true` trên session bus rồi đọc lại. Body: `{}` (không dùng).

```json
{ "ok": true, "a11yEnabled": true }
```

#### `GET /api/desktop/apps?onlyWithWindows=<bool>`

Liệt kê ứng dụng trong registry AT-SPI và các cửa sổ (role `Frame`/`Window`) của chúng. `onlyWithWindows` mặc định `false` (truyền giá trị không phải boolean trả `{"ok": false, "error": "onlyWithWindows phải là true hoặc false"}`).

```json
{
  "ok": true,
  "apps": [
    {
      "ref": "OjEuNDJ8L29yZy9hMTF5L2F0c3BpL2FjY2Vzc2libGUvMjE0NzQ4MzY0Nw",
      "name": "zenity",
      "pid": 2010847,
      "windows": [
        {
          "ref": "OjEuNDJ8L29yZy9hMTF5L2F0c3BpL2FjY2Vzc2libGUvMg",
          "title": "MuopDeskTest",
          "focused": true
        }
      ]
    }
  ]
}
```

#### `POST /api/desktop/tree`

Đọc cây giao diện AT-SPI theo BFS (lô 8 nút đồng thời). Mọi trường body đều tùy chọn:

| Trường | Kiểu | Mặc định / Giới hạn | Ghi chú |
| :--- | :--- | :--- | :--- |
| `ref` | string | | Gốc cây (ưu tiên cao hơn `app`/`window`). |
| `app` | string | | Tên ứng dụng (không phân biệt hoa thường) hoặc `ref`. |
| `window` | string | | Tiêu đề cửa sổ (không phân biệt hoa thường) hoặc `ref`. Nếu `ref`/`app`/`window` đều trống thì duyệt từ gốc registry. |
| `maxDepth` | int | `4` (kẹp `0..=8`) | `0` chỉ trả nút gốc. |
| `maxNodes` | int | `200` (kẹp `1..=600`) | Số nút tối đa trả về. |
| `interactiveOnly` | bool | `false` | Chỉ trả nút có interface tương tác (`Action`, `EditableText`, `Value`, `Selection`) hoặc role tương tác (nút bấm, ô nhập, menu, check box, slider, tab...). |

```json
{
  "ok": true,
  "truncated": false,
  "nodes": [
    {
      "ref": "...",
      "role": "push button",
      "name": "OK",
      "description": "",
      "states": ["focusable", "enabled", "showing", "visible"],
      "actions": ["press"],
      "bounds": { "x": 240, "y": 92, "w": 84, "h": 34, "space": "window" },
      "depth": 2,
      "parentRef": "...",
      "childCount": 0
    }
  ]
}
```

`text` (preview tối đa `200` ký tự), `value` (số thực hữu hạn), `bounds` (`CoordType::Window`, nên `space` luôn là `"window"`) và `parentRef` được bỏ qua khi không có. `states` chỉ giữ tối đa 17 trạng thái rút gọn (`active`, `focused`, `focusable`, `enabled`, `editable`, `read-only`, `checked`, `pressed`, `expandable`, `expanded`, `collapsed`, `selected`, `showing`, `visible`, `busy`, `required`, `indeterminate`).

#### `POST /api/desktop/find`

Tìm nút trong cây AT-SPI theo điều kiện (chỉ khớp nút có state `Showing` hoặc tập state rỗng). Body:

| Trường | Kiểu | Mặc định / Giới hạn | Ghi chú |
| :--- | :--- | :--- | :--- |
| `app`, `window` | string | | Phạm vi tìm (tên/tiêu đề không phân biệt hoa thường hoặc `ref`). |
| `role` | string | | Vai trò AT-SPI (không phân biệt hoa thường; `push button` cũng khớp `button`). |
| `name` | string | | Tên khớp chính xác (không phân biệt hoa thường). |
| `nameContains` | string | | Tên chứa chuỗi con (không phân biệt hoa thường). |
| `text` | string | | Văn bản của nút (interface `Text`, không phải mật khẩu) chứa chuỗi con (không phân biệt hoa thường, quét theo trang `20_000` ký tự). |
| `limit` | int | `20` (kẹp `1..=100`) | Số kết quả tối đa. |

Lưu ý: tool MCP `desk_find` yêu cầu ít nhất một điều kiện lọc (`role`, `name`, `nameContains` hoặc `text`).

```json
{ "ok": true, "nodes": [ /* mảng NodeInfo như /api/desktop/tree */ ] }
```

#### `POST /api/desktop/act`

Thực hiện hành động trên một nút qua AT-SPI. Body: `{ "ref": "<ref>", "action": "<tên>", "value"?: <number | string> }`.

- `focus`: gọi `Component.GrabFocus`.
- `setValue`: gọi `Value.SetCurrentValue` với `value` là số hữu hạn trong `[minimum, maximum]`.
- `select`: có `value` (chỉ số `0`-based hoặc tên con) thì gọi `Selection.SelectChild` trên nút; không có `value` (và nút không công bố action `"select"`) thì chọn chính nút đó trên nút cha có `Selection`.
- Các hành động khác qua `Action.DoAction`: `press`/`click` ánh xạ sang `press` → `click` → `activate`; `toggle` ánh xạ `toggle` (hoặc `press`/`click`/`activate` với nút check/toggle); `expand`/`collapse` có dự phòng `expand or collapse`, `expand/collapse`, `toggle`; tên khác khớp chính xác tên action nút công bố. Nếu không hỗ trợ, lỗi liệt kê danh sách hành động hợp lệ của nút.

```json
{
  "ok": true,
  "performed": true,
  "after": null
}
```

`after` là `NodeInfo` đọc lại ngay sau hành động, hoặc `null` nếu hành động làm đóng cửa sổ / hủy nút. Nếu nút trước hành động là trường mật khẩu, `after` vẫn ẩn `text`/`value`.

#### `POST /api/desktop/text`

Đọc hoặc sửa văn bản của nút qua `Text` / `EditableText`. Body: `{ "ref": "<ref>", "op": "get" | "set" | "insert" | "append" | "clear", "text"?: "<string>", "position"?: <int> }`.

- `get`: đọc tối đa `20_000` ký tự bắt đầu từ `position` (mặc định `0`, tính theo chỉ số ký tự trong `0..=character_count`). Bị từ chối trên trường mật khẩu.
- `set`, `clear`: thay toàn bộ nội dung qua `EditableText.SetTextContents` (`set` cần `text`; `clear` ghi chuỗi rỗng).
- `insert`, `append`: cần `text`; `insert` chèn tại `position` (mặc định cuối văn bản); `append` nối vào cuối. Nếu nút không có `EditableText`, lỗi gợi ý `desk_act focus` rồi `screen_type`.

```json
{ "ok": true, "performed": true, "text": "xin chào Mướp", "truncated": false }
```

Khi `op: "get"` bị cắt trang, phản hồi có `"truncated": true, "nextPosition": 20000`. Với `set`/`insert`/`append`/`clear`, trường `text` và `nextPosition` không xuất hiện.

#### `POST /api/desktop/launch`

Khởi chạy ứng dụng cài trên máy theo desktop ID hoặc `Name` (khớp chính xác, không phân biệt hoa thường) từ `XDG_DATA_HOME/applications` và `XDG_DATA_DIRS/applications` (`Type=Application`, bỏ qua `Hidden=true`). Chạy bằng `gio launch` (dự phòng `gtk-launch`), không chạy trực tiếp trường `Exec`.

- Body: `{ "app": "org.gnome.Calculator", "args": ["/tmp/demo.txt"] }` (`args` tùy chọn).
- Từ chối `app` rỗng, dài > `255` ký tự, chứa `/` hoặc ký tự điều khiển; từ chối `args` bắt đầu bằng `-` hoặc chứa ký tự điều khiển.
- Không tìm thấy ứng dụng trả lỗi kèm tối đa 5 gợi ý `.desktop` gần nhất.

```json
{ "ok": true }
```

*(Trường `pid` không xuất hiện trên Linux vì `gio`/`gtk-launch` không trả PID của ứng dụng đích.)*

#### `POST /api/desktop/open`

Mở URL hoặc đường dẫn bằng ứng dụng mặc định qua `gio open` (dự phòng `xdg-open`).

- Body: `{ "target": "https://example.org" }`.
- Chỉ chấp nhận đường dẫn tuyệt đối tồn tại trên đĩa, hoặc URL `http://`, `https://` (có host hợp lệ), `file://...`, `mailto:...`; từ chối ký tự điều khiển.

```json
{ "ok": true }
```

#### `POST /api/desktop/notify`

Gửi thông báo desktop (không chờ phản hồi) bằng `notify-send`.

- Body: `{ "title": "Hoàn tất", "body"?: "Đã chạy xong", "urgency"?: "low" | "normal" | "critical" }` (`urgency` mặc định `"normal"`).
- `title` không rỗng, cắt tối đa `128` ký tự; `body` cắt tối đa `2048` ký tự; không cho ký tự NUL.

```json
{ "ok": true, "id": 42 }
```

*(`id` có thể là `null` nếu `notify-send` không hỗ trợ `--print-id`.)*

#### `POST /api/desktop/dialog`

Hiện hộp thoại `zenity` và chờ người dùng phản hồi.

- Body: `{ "kind"?: "info" | "question" | "entry" | "list", "title"?: "<string>", "text": "<string>", "default"?: "<string>", "options"?: ["..."], "timeoutSecs"?: <1..120> }`.
- Mặc định: `kind: "question"`, `title: "Mướp Agent"`, `timeoutSecs: 60`. `kind: "list"` cần `options` không rỗng. Với `kind: "question"`, `default: "cancel"` chọn sẵn nút Hủy (`--default-cancel`). Hết giờ server gửi `SIGTERM` (rồi `SIGKILL` sau 500 ms) tới nhóm tiến trình của `zenity` và trả `button: "timeout"`.

```json
{ "ok": true, "button": "ok", "answer": "xin chào Mướp" }
```

`button` là `"ok" | "cancel" | "timeout"`. Trường `answer` chỉ có khi `button == "ok"` và `kind` là `"entry"` hoặc `"list"`.

#### `POST /api/desktop/media`

Điều khiển trình phát media qua MPRIS trên session D-Bus (`org.mpris.MediaPlayer2.*`).

- Body: `{ "op": "list" | "status" | "play" | "pause" | "toggle" | "next" | "previous", "player"?: "<string>" }`.
- Bỏ trống `player`: ưu tiên trình phát đang `"Playing"`, không có thì lấy trình phát đầu tiên. Truyền `player`: khớp chính xác rồi khớp chứa chuỗi con (bỏ tiền tố `org.mpris.MediaPlayer2.`, không phân biệt hoa thường).

```json
{ "ok": true, "players": ["spotify", "vlc"] }
```

```json
{ "ok": true, "player": "spotify", "status": "Playing", "title": "Demo", "positionUs": 12000000 }
```

Với `play`/`pause`/`toggle`/`next`/`previous`: `{ "ok": true, "player": "spotify" }`.

#### `GET /api/desktop/policy` và `POST /api/desktop/policy`

Đọc hoặc đặt chính sách dùng chuột thống nhất cho cả AI Agent (`POST /api/screen/input`) lẫn điều khiển từ xa qua Flutter (`POST /api/screen/authorize-pointer`, `screen:authorize-pointer`, `screen:input`). Lưu trong SQLite `app_settings` khóa `desktop.pointer_policy` (cache trong RAM để không truy vấn DB cho từng lần rê chuột), **mặc định `"allow"`** (giá trị cũ `"confirm"` trong DB tự quy về `"allow"`, không còn cơ chế hộp thoại hỏi khi dùng chuột).

- `GET /api/desktop/policy` → `{ "ok": true, "policy": "allow" }`
- `POST /api/desktop/policy` với `{ "policy": "allow" | "deny" }` → `{ "ok": true, "policy": "deny" }`
  - Sau khi lưu thành công, máy chủ broadcast sự kiện Socket.IO **`desktop:policy`** trên namespace `/` tới mọi client (được tuần tự hóa bởi khóa `UPDATE` để tránh lệch thứ tự khi nhiều máy cùng đổi):

```json
{ "policy": "deny", "pointerEventsLast10Min": 0 }
```

### 25.3. Chính sách chuột thống nhất (`POST /api/screen/input`, `POST /api/screen/authorize-pointer` và Socket.IO)

Chính sách chuột gồm 2 mức (`allow` mặc định | `deny`, không mở hộp thoại hỏi xác nhận) được áp dụng **thống nhất** cho cả AI Agent (MCP) lẫn điều khiển chuột từ xa qua Flutter.

#### `POST /api/screen/input` (loopback-only cho MCP)

- **Phân quyền:** chỉ chấp nhận từ loopback cục bộ; nếu peer không phải loopback hoặc đi qua Reverse Tunnel Proxy (`ProxyActorContext.via_proxy == true`), trả HTTP `403` `{"ok": false, "pointer": <bool>, "error": "REST /api/screen/input chỉ cho phép gọi từ máy cục bộ (MCP)"}`.
- **Body:** `{ "autoEnableControl"?: true, "reason"?: "<string>", "unit"?: "normalized" | "pixel", "secret"?: false, "events": [...] }`.
  - `reason` (tùy chọn): lý do không dùng được `desk_*`; REST trim và cắt tối đa `200` ký tự Unicode (MCP cắt `500` ký tự trước khi gửi).
  - `secret` (tùy chọn, mặc định `false`): đánh dấu lô phím nhạy cảm (mã PIN, mật khẩu mở khóa màn hình). Khi `true`, log debug chỉ ghi `count=N secret=true ***`, `reason` không vào ledger, và `Debug` của body che nội dung. Dùng khi MCP cục bộ gõ chuỗi nhạy cảm. Route này chỉ nhận từ loopback (xem trên). App Flutter gửi mã PIN mở khóa bằng sự kiện socket `screen:secret-input` (mục 8.35): payload `{events:[{...sự kiện bàn phím, delayMs?}]}`, ack `{ok, error, status}`; chỉ nhận `KeyDown`/`KeyUp`/`Text` (từ chối sự kiện con trỏ, lô rỗng hoặc quá 256 sự kiện), từ chối vai trò viewer và client cục bộ, không ghi nội dung phím vào log.
- **Trường `pointer` trong mọi phản hồi (kể cả lỗi):**
  - `true` nếu `events` chứa ít nhất một sự kiện con trỏ (`move`, `mouse_down`, `mouse_up`, `scroll`).
  - `false` nếu chỉ có bàn phím hoặc nhả phím (`key_down`, `key_up`, `text`, `release_all`) — bỏ qua chính sách chuột và không ghi sổ.
- **Phản hồi mẫu:**
  - Thành công: `{ "ok": true, "pointer": true, "applied": 3, "status": { /* ScreenStatus */ } }`
  - Bị chặn bởi chính sách `deny`: `{ "ok": false, "pointer": true, "error": "Chính sách đang chặn dùng chuột. Hãy dùng các công cụ desk_* để thao tác trực tiếp." }`

#### `POST /api/screen/authorize-pointer` (Flutter qua LAN / Reverse Tunnel)

Kiểm tra chính sách dùng chuột trên máy chủ trước khi bật điều khiển chuột từ xa trong ứng dụng Flutter (`server/src/api/screen.rs`). Không mở hộp thoại hỏi.

- **Phân quyền:** gắn trên `api::router()`; vai trò `viewer` bị chặn HTTP `403` `{"ok": false, "error": "Vai trò viewer không được phép điều khiển desktop."}`.
- **Body (tùy chọn):** `{ "reason"?: "<string>" }` (trim và cắt tối đa `200` ký tự Unicode; nếu trống dùng mặc định `"Điều khiển từ xa qua ứng dụng"`).
- **Phản hồi (`200`):**
  - Được phép (`allow`): ghi 1 mục vào sổ con trỏ (`source = "remote"`) và trả `{ "ok": true, "policy": "allow" }`.
  - Bị từ chối (`deny`): không ghi sổ và trả `{ "ok": false, "policy": "deny", "error": "<thông báo tiếng Việt>" }`.

#### Sự kiện Socket.IO liên quan (`server/src/socket/mod.rs`)

- **`desktop:policy`** (server → client): broadcast toàn namespace `/` khi `POST /api/desktop/policy` lưu thành công và gửi riêng cho socket sau `request-screen-status`. Payload: `{ "policy": "allow" | "deny", "pointerEventsLast10Min": <int> }`.
- **`screen:authorize-pointer`** (client → server, có ack): kiểm tra chính sách dùng chuột từ xa qua socket (dùng lý do mặc định `"Điều khiển từ xa qua ứng dụng"`).
  - Vai trò `viewer` → ack `{ "ok": false, "error": "Vai trò viewer không được phép điều khiển máy." }`.
  - Kết nối cục bộ (`!isRemoteClient`) → ack `{ "ok": false, "error": "Chỉ hỗ trợ điều khiển từ xa khi kết nối từ thiết bị khác." }`.
  - Kết nối từ xa hợp lệ → gọi cùng logic với `POST /api/screen/authorize-pointer` và trả ack `{ "ok": true, "policy": "allow" }` hoặc `{ "ok": false, "policy": "deny", "error": ... }`.
- **`screen:input-blocked`** (server → từng socket): khi socket từ xa gửi `screen:input` có sự kiện con trỏ (`move`, `mouse_down`, `mouse_up`, `scroll`), server kiểm tra nhanh `check_pointer_allowed_now()`. Nếu chính sách là `deny`, server bỏ qua sự kiện và phát:
  - `{ "policy": "deny", "error": "<thông báo tiếng Việt>" }`
  - Giới hạn tần suất tối đa `1` lần/giây cho mỗi socket để tránh ngập sự kiện khi rê chuột. Các sự kiện bàn phím (`key_down`, `key_up`, `text`) và `release_all` vẫn đi qua không bị chính sách chuột chặn.

#### Chi tiết áp dụng 2 mức chính sách (`allow` | `deny`)

- **Ghi sổ con trỏ (`desktop::ledger`):** vòng đệm RAM tối đa `200` mục, chỉ ghi khi yêu cầu **được phép thực thi** (`source = "mcp"` từ `/api/screen/input` có `pointer: true`, hoặc `source = "remote"` từ `/api/screen/authorize-pointer` / `screen:authorize-pointer`). Yêu cầu bị `deny` không tăng sổ.
- **`allow` (Cho phép dùng chuột, mặc định):** ghi sổ và cho thực thi ngay không hỏi xác nhận.
- **`deny` (Không cho dùng chuột):** từ chối ngay với `"Chính sách đang chặn dùng chuột. Hãy dùng các công cụ desk_* để thao tác trực tiếp."` (không ghi sổ).

Lớp bọc MCP (`muop-agent-server mcp`, stdio) cung cấp 11 tool `desk_*` tương ứng và trường `reason` cho 4 tool chuột (`screen_click`, `screen_move`, `screen_scroll`, `screen_input`); xem `AGENTS.md` mục 8.25.

---

## 26. Cập nhật OTA (`/api/update/*` & `release-*` CLI)

Dịch vụ kiểm tra manifest đã ký Ed25519 trên VPS, tải nền và xác minh SHA-256 gói cài đặt (`.deb` / `.pkg`), chạy script cài tách rời có cơ chế rollback và đồng bộ trạng thái thời gian thực tới Flutter. Nguồn: `server/src/api/update.rs`, `server/src/update/{sign,manifest,state,download,apply,service}.rs`, `packaging/update/apply-{linux,macos}.sh`.

### 26.1. Đối tượng `UpdateStatus` và sự kiện Socket.IO `update:status`

Mọi endpoint trạng thái và sự kiện Socket.IO **`update:status`** (server → client trên namespace `/`, gửi ngay khi kết nối và broadcast mỗi khi cấu hình, pha hoặc tiến độ tải đổi) đều dùng chung cấu trúc JSON camelCase `UpdateStatus`:

```json
{
  "ok": true,
  "currentVersion": "1.1.22-22",
  "platform": "linux",
  "components": { "server": true, "ui": true },
  "state": "available",
  "latestVersion": "1.2.0-1",
  "notes": "## Có gì mới\n- Cập nhật OTA",
  "publishedAt": "2026-12-25T10:00:00Z",
  "mandatory": false,
  "checkedAt": "2026-12-25T10:05:00Z",
  "progress": null,
  "error": null,
  "blockedReason": null,
  "apkUrl": "https://agents.muop.vn/assets/downloads/muop-agent-1.2.0-1.apk",
  "installCommand": "curl -fsSL https://agents.muop.vn/install.sh | sh",
  "mobile": {
    "latestVersion": "1.2.0-1",
    "publishedAt": "2026-12-25T10:00:00Z",
    "notes": "## Có gì mới\n- Cập nhật OTA",
    "apkUrl": "https://agents.muop.vn/assets/downloads/muop-agent-1.2.0-1.apk"
  },
  "client": {
    "latestVersion": "1.2.0-1",
    "publishedAt": "2026-12-25T10:00:00Z",
    "notes": "## Có gì mới\n- Cập nhật OTA",
    "apkUrl": "https://agents.muop.vn/assets/downloads/muop-agent-1.2.0-1.apk",
    "linuxUiUrl": "https://agents.muop.vn/assets/downloads/muop-agent-ui_1.2.0-1_amd64.deb",
    "macosPkgUrl": "https://agents.muop.vn/assets/downloads/muop-agent-macos-1.2.0-1.pkg"
  },
  "config": {
    "url": "https://agents.muop.vn",
    "autoCheck": true
  }
}
```

| Trường | Kiểu | Ý nghĩa |
| :--- | :--- | :--- |
| `ok` | `bool` | `false` khi `state == "failed"` hoặc thao tác vừa thực hiện bị từ chối/lỗi; `true` trong các trường hợp còn lại. |
| `currentVersion` | `string` | Phiên bản máy chủ hiện tại (`MAJOR.MINOR.PATCH-BUILD`, lấy từ `infra::app_version::app_version()`; trong chế độ `MUOP_ISOLATED=1` có thể ghi đè qua `MUOP_UPDATE_FAKE_VERSION`). |
| `platform` | `string` | `"linux"` hoặc `"macos"` (theo nền tảng máy chủ). |
| `components` | `{ server: bool, ui: bool }` | Các thành phần đã cài bằng gói hệ thống trên máy chủ (`dpkg-query` với `muop-agent-server` / `muop-agent-ui` trên Linux; `pkgutil --pkg-info` với `vn.muop.agents.server` / `vn.muop.agents.ui` trên macOS). |
| `state` | `string` | Một trong 8 pha: `"idle"` \| `"checking"` \| `"available"` \| `"downloading"` \| `"ready"` \| `"installing"` \| `"restarting"` \| `"failed"`. |
| `latestVersion` | `string \| null` | Phiên bản mới nhất đã xác minh chữ ký. Nếu manifest có phiên bản cũ hơn hoặc bằng `currentVersion`, server từ chối hạ cấp, giữ `state: "idle"` và đặt `latestVersion = currentVersion`. |
| `notes` | `string` | Ghi chú phát hành (Markdown) từ manifest; chuỗi rỗng nếu không có. |
| `publishedAt` | `string \| null` | Thời điểm phát hành trên manifest (RFC 3339), hoặc `null` nếu rỗng. |
| `mandatory` | `bool` | `true` khi có bản mới hơn và `manifest.mandatory == true` hoặc `manifest.minSupportedVersion > currentVersion`. |
| `checkedAt` | `string \| null` | Thời điểm kiểm tra manifest hợp lệ gần nhất (RFC 3339). |
| `progress` | `{ downloadedBytes: int, totalBytes: int } \| null` | Tiến độ tải tính theo byte thực tế trên đĩa (chỉ khác `null` khi `state == "downloading"`, phát tối đa ~4 lần/giây; giữ ở RAM, không ghi SQLite). |
| `error` | `string \| null` | Thông báo lỗi tiếng Việt. Khi `state == "idle"` và `config.url` rỗng thì trả `"Chưa cấu hình địa chỉ cập nhật"`. |
| `blockedReason` | `string \| null` | Lý do tiếng Việt chặn cài đặt khi đang có lượt chat hoặc kế hoạch PM ở trạng thái khóa đang chạy; `null` khi rảnh. |
| `apkUrl` | `string \| null` | `<config.url>/assets/downloads/<file>` khi manifest khai báo asset `android-apk`; ngược lại `null`. |
| `installCommand` | `string \| null` | `curl -fsSL <config.url>/install.sh | sh` cho máy khách cài thủ công; `null` khi `config.url` rỗng. |
| `mobile` | `{ latestVersion, publishedAt, notes, apkUrl }` | Bản phát hành cho app di động (Android/iOS), TÁCH khỏi `state`/`latestVersion` của nhóm server + UI: luôn lấy từ manifest đã xác minh gần nhất (`latestVersion` là `version` của manifest, không bị ép về `currentVersion` khi server đã mới nhất). Các trường là `null`/rỗng khi chưa kiểm tra lần nào. `apkUrl` bằng `apkUrl` cấp trên. App tự so `latestVersion` với phiên bản của chính nó. |
| `client` | `{ latestVersion, publishedAt, notes, apkUrl, linuxUiUrl, macosPkgUrl }` | Bản phát hành cho ỨNG DỤNG TRÊN THIẾT BỊ ĐANG KẾT NỐI (Android, iOS, Linux, macOS), tách khỏi `state`/`latestVersion` của máy chủ + giao diện của máy đang kết nối. Lấy từ manifest đã xác minh gần nhất; `latestVersion` là `version` thật của manifest. Mỗi URL là `<config.url>/assets/downloads/<file>` hoặc `null` khi manifest thiếu gói (`android-apk`, `linux-amd64-ui`, `macos-arm64-pkg`). Là phần mở rộng của `mobile` (giữ lại cho app cũ). Máy chỉ cài client dùng khối này để tự cập nhật. |
| `config` | `{ url: string, autoCheck: bool }` | `url` CỐ ĐỊNH theo bản build: `https://agents.muop.vn`, chỉ đổi khi biên dịch với biến môi trường `MUOP_UPDATE_URL` (không đọc từ DB, app không sửa được). `autoCheck` lưu trong `app_settings` (`update.auto_check`). |

### 26.2. Phân quyền và mã lỗi chung

- Gắn trên `api::router()` (`server/src/api/mod.rs`).
- **Vai trò `viewer`** (`ProxyActorContext.role == "viewer"` qua Reverse Tunnel / proxy):
  - Được phép đọc `GET /api/update/status`, `GET /api/update/config` và gọi `POST /api/update/check`.
  - Bị chặn bằng HTTP `403` `{"ok": false, "error": "Vai trò viewer không được phép thay đổi hoặc cài đặt bản cập nhật."}` trên `POST /api/update/download`, `POST /api/update/cancel`, `POST /api/update/apply` và `POST /api/update/config`.

### 26.3. Danh sách route `/api/update/*`

| Method | Path | Body | Mã HTTP & Phản hồi |
| :--- | :--- | :--- | :--- |
| `GET` | `/api/update/status` | | `200`: `UpdateStatus` từ trạng thái đã lưu (không gọi mạng). |
| `POST` | `/api/update/check` | `{}` | `200`: tải `<url>/assets/downloads/latest.json` (≤ 1 MiB) và `latest.json.sig` (≤ 4 KiB), xác minh chữ ký Ed25519 và schema = `1`, trả `UpdateStatus`. Nếu chưa cấu hình URL, lỗi mạng, chữ ký sai hoặc manifest sai hợp đồng: vẫn trả `200` với `ok: false`, **giữ nguyên `state` trước đó** (`idle`/`available`/`ready`) và ghi `error` tiếng Việt. Nếu đang `downloading`/`installing`/`restarting` thì trả `200` với `ok: false` và trạng thái hiện tại. |
| `POST` | `/api/update/download` | `{}` | `200`: bắt đầu tải nền các gói theo `(platform, components)` vào `<app_data_dir>/updates/<ver>/<file>.part` (`curl -fL -sS -C -`), trả ngay `UpdateStatus` (`state: "downloading"`). Khi tải xong xác minh kích thước + SHA-256 (sai thì xóa file và chuyển `state: "failed"`), đúng thì đổi tên sang `<file>`, dọn thư mục bản cũ (giữ `current/`) và phát `state: "ready"`.<br>`400`: `UpdateStatus` (`ok: false`, `error` tiếng Việt) khi chưa cấu hình URL, chưa có manifest mới hơn, hoặc đang `installing`/`restarting`.<br>`403`: vai trò `viewer`. |
| `POST` | `/api/update/cancel` | `{}` | `200`: dừng `curl` đang tải (xóa `.part`) hoặc xóa gói ở trạng thái `ready`, đưa `state` về `available` (hoặc `idle`), trả `UpdateStatus` (`ok: true`).<br>`409`: `UpdateStatus` (`ok: false`, `error: "Đang cài đặt bản cập nhật, không thể hủy."`) khi đang `installing` hoặc `restarting`.<br>`403`: vai trò `viewer`. |
| `POST` | `/api/update/apply` | `{ "password"?, "savePassword"?, "force"? }` | Xem chi tiết phản hồi `ApplyResponse` bên dưới (`200`, `400`, `403`, `409`, `500`). |
| `GET` | `/api/update/config` | | `200`: `{ "ok": true, "url": "<string>", "autoCheck": <bool> }` (`url` là địa chỉ cố định của bản build). |
| `POST` | `/api/update/config` | `{ "autoCheck"? }` | `200`: `{ "ok": true, "url": "<URL cố định>", "autoCheck": <bool>, "status": UpdateStatus }`. Trường `url` gửi lên (nếu có) bị BỎ QUA: URL cập nhật không đổi được qua API hay app.<br>`403`: vai trò `viewer`. |

#### Chi tiết `POST /api/update/apply`

- **Body (tùy chọn, mặc định `{}`):**
  - `password` (`string`, tùy chọn): mật khẩu `sudo` / quản trị viên cho lần cài đặt này.
  - `savePassword` (`bool`, mặc định `false`): nếu `true`, lưu mật khẩu vào cột mật khẩu của mục `"Máy này"` trong bảng `ssh_hosts`. Nếu sau đó `apply.sh` báo lỗi `"Mật khẩu không đúng"` khi dùng mật khẩu đã lưu, server tự xóa mật khẩu đã lưu này.
  - `force` (`bool`, mặc định `false`): nếu `true`, bỏ qua điều kiện chặn khi đang có lượt chat hoặc kế hoạch PM hoạt động.
- **Phản hồi `ApplyResponse`:** `{ ok, needsPassword?, passwordKind?, blockedReason?, error?, status: UpdateStatus }`:
  - **HTTP `400`** (`ok: false`, `error: "Chưa có gói cập nhật nào sẵn sàng để cài đặt."`): khi trạng thái không phải `ready` (hoặc `failed` còn đủ gói đã tải trên đĩa) hay tệp gói trên đĩa bị thiếu/lệch kích thước.
  - **HTTP `403`** (`ok: false`, `error`): vai trò `viewer`.
  - **HTTP `409` — Đang cài đặt** (`ok: false`, `error: "Đang cài đặt bản cập nhật."`): khi `state` đang là `installing` hoặc `restarting`.
  - **HTTP `409` — Đang bận lượt chat / PM** (`ok: false`, `blockedReason: "Đang có N lượt chat đang chạy..."`, `error` cùng nội dung): khi có lượt chat hoặc kế hoạch PM đang khóa và `force` là `false`. Client hiển thị lý do và chỉ gửi lại với `force: true` khi người dùng xác nhận cài bắt buộc.
  - **HTTP `200` — Cần mật khẩu (`needsPassword`)**: khi máy cần mật khẩu `sudo` (`geteuid() != 0` và `sudo -n true` thất bại), chưa có mật khẩu lưu ở `"Máy này"` và request không kèm `password`:
    ```json
    {
      "ok": false,
      "needsPassword": true,
      "passwordKind": "sudo",
      "error": "Cần mật khẩu sudo để cài đặt bản cập nhật.",
      "status": { /* UpdateStatus ở state "ready" hoặc "failed" */ }
    }
    ```
  - **HTTP `200` — Đã khởi chạy cài đặt tách rời**: ghi mật khẩu vào tệp tạm quyền `0600` (`<updates_dir>/.pw-<uuid>`, tuyệt đối không truyền mật khẩu qua `argv` hay biến môi trường), chép `apply.sh` vào `<updates_dir>/<ver>/apply.sh` (`0700`), lưu `state: "installing"` vào SQLite rồi khởi chạy tách rời (`systemd-run --user --collect` trên Linux, `launchctl submit` trên macOS, dự phòng `setsid`). Trả `{ "ok": true, "status": { ..., "state": "installing" } }`.
  - **HTTP `500`** (`ok: false`, `error`): lỗi lưu mật khẩu, tạo file tạm hoặc không khởi chạy được tiến trình cài đặt.

### 26.4. Subcommand CLI ký và xác minh phát hành (`release-*`)

Binary `muop-agent-server` tích hợp 3 lệnh con chạy độc lập (thoát ngay trước khi mở cổng HTTP/DB; mã thoát `0` khi hợp lệ, `1` khi lỗi kèm thông báo tiếng Việt trên `stderr`):

```bash
# 1. Sinh cặp khóa Ed25519 (muop-update-ed25519.key quyền 0600 + muop-update-ed25519.pub quyền 0644; không ghi đè file cũ)
muop-agent-server release-keygen --out <thư-mục>

# 2. Kiểm tra hợp đồng JSON manifest (schema=1, version, tên file an toàn, size>0, sha256 64 hex) rồi ký Ed25519 ra base64
muop-agent-server release-sign --key <muop-update-ed25519.key> --manifest <latest.json> --out <latest.json.sig>

# 3. Xác minh chữ ký Ed25519 (verify_strict) và cấu trúc manifest bằng khóa nhúng sẵn (builtin) hoặc file khóa công khai
muop-agent-server release-verify --pub builtin --manifest <latest.json> --sig <latest.json.sig>
muop-agent-server release-verify --pub <muop-update-ed25519.pub> --manifest <latest.json> --sig <latest.json.sig>
```

---

## 27. Thùng rác

`GET /api/trash` trả `{ ok: true, conversations, projects }`. Mỗi mục conversation gồm `{ id, title, projectName, projectPath, source, hiddenAt, accountId?, accountLabel? }`. `accountId` là mã sandbox và `accountLabel` là nhãn đã lưu. Trường rỗng được bỏ qua, kể cả khi thiếu nhãn. Với Main, hai trường này được bỏ qua. Mỗi mục project gồm `{ name, projectPath, sessionCount, hiddenAt }`.

`POST /api/trash/restore` và `POST /api/trash/purge` nhận `{ kind, id }`, với `kind` là `conversation` hoặc `project`. `id` là mã conversation hoặc tên project. `POST /api/trash/purge-all` không cần body. Purge xóa dữ liệu trên đĩa và dọn liên kết tài khoản của conversation đã xóa. Các thao tác này suy tài khoản từ dữ liệu conversation.

---

## 28. Nhận dạng giọng nói (TinyASR)

Mô hình TinyASR (`dkaraush/tinyasr`, gói INT4 từ `TelegramMessenger/TinyASR` + `silero_vad.onnx`) chạy cục bộ trên Rust server, lưu tại `~/.local/share/muop-agent/asr/`. Ngôn ngữ mặc định là `vi` (lưu trong `app_settings.asr_language`).

### REST

| Method | Path | Body | Phản hồi |
| :--- | :--- | :--- | :--- |
| `GET` | `/api/asr/status` | | `AsrStatus`: `{ language, languageLabel, ready, vadInstalled, downloading, downloadLanguage, downloadStage, downloadProgress, downloadedBytes, totalBytes, error, sampleRate, models: [{ code, label, fileName, sizeMb, installed }] }`. |
| `POST` | `/api/asr/download` | `{ "language"? }` | Bắt đầu tải `silero_vad.onnx.gz` (nếu thiếu) và gói `.tzf.gz` tương ứng; trả `{ ok, status, error? }`. Tiến độ phát realtime qua sự kiện `asr:status`. |
| `POST` | `/api/asr/language` | `{ "language": "vi" \| "en" \| ... }` | Lưu ngôn ngữ ưu tiên và phát `asr:status`; trả `{ ok, status, error? }`. |
| `POST` | `/api/asr/transcribe` | `{ "audioBase64": "<WAV hoặc PCM16 16kHz mono>", "language"? }` | Chuyển âm thanh thành chữ (offline full-context); trả `{ ok, language, text }` hoặc `412` (`model_not_installed` / `model_downloading`). |
| `GET` | `/api/asr/files/:name` | | Tải tệp mô hình đã giải nén trên server (để app trong LAN tải nhanh thay vì tải lại từ HuggingFace). `:name` chỉ nhận `silero_vad.onnx` hoặc `fileName` của một gói trong catalog (ví dụ `vi.tzf`, `en-es-it-pt.tzf`). Thành công: `200` stream nhị phân (`Content-Type: application/octet-stream`, có `Content-Length`, không đọc cả tệp vào RAM). Tên ngoài whitelist (hoặc chứa `/`, `..`): `400 { ok: false, error }`. Tệp chưa có trên server hoặc nhỏ hơn 1024 byte: `404 { ok: false, error }`. |

### Socket.IO

- Server → Client:
  - `asr:status`: phát khi kết nối mới, đổi ngôn ngữ, hoặc cập nhật tiến độ tải mô hình (`AsrStatus`).
  - `asr:partial`: `{ sessionId, committed, partial, text }` trong khi người dùng đang nói.
  - `asr:final`: `{ sessionId, text }` sau lượt giải mã đầy đủ ngữ cảnh khi kết thúc ghi âm.
- Client → Server:
  - `asr:start` (ack): `{ language? }` → `{ ok, sessionId, language, sampleRate }` hoặc `{ ok: false, errorCode, error, status? }`.
  - `asr:audio`: `{ sessionId, pcm16Base64 }` (PCM 16-bit little-endian mono 16 kHz).
  - `asr:stop` (ack): `{ sessionId }` → `{ ok, sessionId, text, error? }`.
  - `asr:cancel`: `{ sessionId }` — hủy phiên đang chạy.



### Nhịp kiểm tra sức khỏe task PM (`health_check`)

Mỗi 10 phút (`MUOP_PM_HEALTH_INTERVAL_SECS`, chỉ đổi được khi `MUOP_ISOLATED=1`), với mỗi kế hoạch `executing`/`needs_fix` còn worker `running`, server ghi sự kiện `health_check` vào nhật ký PM và đánh thức điều phối viên như mọi sự kiện cần xử lý (phong bì `<muop-pm-event>`, ack bằng `pm_next_event`). Không ghi khi kế hoạch chờ duyệt, không còn worker chạy, hoặc còn `health_check` chưa ack của cùng parent (không chồng sự kiện). Payload: `planId`, `planStatus`, `checkedAt`, `intervalSecs`, `stallAfterSecs` (mặc định 600, `MUOP_PM_STALL_SECS`), `runningCount`, `stalledTasks` (id task), `hint`, và `tasks[]` mỗi worker gồm `planTaskId`, `taskId`, `title`, `model`, `runningSecs`, `idleSecs` (giây từ bước transcript mới nhất, hoặc từ lúc khởi chạy nếu chưa có bước), `lastActivityAt`, `stepCount`, `lastStep`, `streamRunning`, `activeStepType`, `backgroundTasks`, `stalled` (`idleSecs >= stallAfterSecs`). Server KHÔNG tự hủy hay dừng task: điều phối viên tự quyết định (chờ thêm khi đang chạy lệnh dài, hoặc `delegate_cancel` + `pm_add_task replaces`, hoặc `pm_skip_task`).

## API OpenCode v2.7.0

Các route bên dưới dùng cùng địa chỉ máy chủ Mướp, mặc định là `http://<host>:8787`. Lỗi HTTP trả JSON `{"error":"<mô tả tiếng Việt>"}`.

| Phương thức và đường dẫn | Kết quả |
| --- | --- |
| `GET /api/opencode/status` | `{installed, binaryPath, version, serverRunning, configPath, configExists}`. Chỉ kiểm tra tiến trình do Mướp tạo. |
| `GET /api/opencode/config` | `{path, exists, raw, config, providers, model, smallModel, warnings}`. Khi chưa có tệp, `exists=false`, `raw=""`, `config={}`. |
| `POST /api/opencode/config/validate` | Nhận cùng nội dung với PUT. Trả `{ok:true, valid:true, errors:[], warnings}` nếu hợp lệ. Không ghi tệp hay khởi động OpenCode. |
| `PUT /api/opencode/config` | Lưu và trả cùng cấu trúc với GET config. Nếu tiến trình đang chạy, Mướp gọi `POST /api/location/reload` rồi phát Socket.IO `opencode:config:update` với `{}` để client đọc lại. Nếu tải lại thất bại, kết quả vẫn báo đã lưu kèm `warnings`. Sự kiện cũng được phát khi chưa chạy OpenCode. |
| `GET /api/opencode/models` | Mảng `[{id, providerId, modelId, name, provider}]` với `id = opencode:<providerId>/<modelId>`. Khởi động một tiến trình `opencode serve` dùng chung khi cần. Dữ liệu từ `GET /api/model` và `GET /api/provider`, cache tối đa 30 giây, xóa khi lưu. |

Mướp ưu tiên `OPENCODE_CONFIG`, kế đến `$XDG_CONFIG_HOME/opencode/opencode.json`, mặc định `~/.config/opencode/opencode.json`. Dùng `opencode.jsonc` nếu chỉ có tệp này. Bản sao lưu thêm hậu tố `.bak` vào tên tệp cũ. Cả hai tệp được ghi qua tệp tạm cùng thư mục, quyền `0600`, rồi đổi tên nguyên tử.

- Gửi `{"config":{...}}` để cập nhật theo trường, giữ thứ tự và các khóa không gửi lên. Gửi `{"raw":"..."}` để thay toàn bộ tài liệu, kể cả khi cần xóa khóa. Tệp JSONC chấp nhận chú thích và dấu phẩy cuối.
- `provider.*.models` phải là đối tượng. Nếu `model` sai dạng `provider/model` hoặc provider chưa được khai báo, máy chủ trả cảnh báo và vẫn cho lưu.
- Mỗi phần tử `providers` có `{id, name, npm, baseUrl, hasApiKey, apiKeyMasked, models:[{id, name, contextLimit, outputLimit}]}`. Đọc được cả `provider/options/npm` và `providers/settings/package`.
- Các trường `apiKey` trong `raw` và `config` đã được che giống `apiKeyMasked` bằng `••••` và bốn ký tự cuối. Khóa dài tối đa bốn ký tự chỉ hiện `••••`. Gửi chuỗi bắt đầu bằng `••••` để giữ khóa cũ tại cùng vị trí. Nếu chưa có khóa cũ, yêu cầu bị từ chối.
- Kênh SSE nội bộ dùng `GET /api/event` trên cổng loopback riêng của tiến trình do Mướp tạo. UI không cần mật khẩu OpenCode.
