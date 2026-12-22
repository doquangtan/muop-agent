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
13. [Khởi tạo server (setup)](#13-khởi-tạo-server-setup)
14. [Máy SSH](#14-máy-ssh)
15. [Language server và mã nguồn](#15-language-server-và-mã-nguồn)
16. [Docker qua SSH](#16-docker-qua-ssh)
17. [Socket.IO](#17-socketio)
18. [Bridge (máy B điều khiển máy A)](#18-bridge-máy-b-điều-khiển-máy-a)

---

## 1. Trạng thái, meta, quota

### `GET /api/sessions`

`{ "sessions": [SessionSummary] }`: tóm tắt mọi conversation (không kèm steps, files, lanes). Tối đa 500.

### `GET /api/meta`

`MetaPayload`: `projects`, `availableModels`, `effortLevels`, `modelLabels`, `modelContextLimits`, `hostname`, `lanIps`, `port`, `timestamp`. Khi chưa sẵn sàng trả `{ "error": "meta không sẵn sàng" }`.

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
  "hostname": "...",
  "ips": ["192.168.x.x"],
  "port": 8787,
  "timestamp": "2026-11-21T10:00:00+07:00"
}
```

### `GET /api/quota`

`QuotaSnapshot`: `{ "agy": QuotaReport, "claude": QuotaReport, "codex": QuotaReport }`. Ba nguồn lấy song song; nguồn lỗi thì `error` ghi lý do, nguồn còn lại vẫn có dữ liệu. Quota agy lấy từ hub do server quản lý; chưa có trong DB thì server hỏi hub ngay (lần đầu có thể tới khoảng 60 giây). Quota Codex gọi `account/rateLimits/read` (xem `GET /api/quota/codex`).

`QuotaReport`: `{ "provider": "agy" | "claude" | "codex", "groups": [ModelQuotaGroup], "error": "" }`. `ModelQuotaGroup`: `{ displayName, description, buckets: [ModelQuotaBucket] }`. `ModelQuotaBucket`: `{ bucketId, displayName, description, window, remainingFraction, remainingPercent, resetTime }`.

Không có dữ liệu thì `groups` rỗng và `error` ghi lý do; server không trả số cũ hay số mặc định.

### `GET /api/quota/agy`

Quota Antigravity, đọc từ bảng `agy_account` (hub do server quản lý). Chưa có số liệu thì server hỏi hub ngay. Không còn đọc TUI.

### `GET /api/quota/claude`

Quota Claude Code CLI, đọc từ endpoint usage của Anthropic (không phụ thuộc tiến trình).

### `GET /api/quota/codex`

`QuotaReport` của Codex (ChatGPT), đọc `account/rateLimits/read` của codex app-server. Nhóm `Codex (<gói>)` có hai bucket: `five_hour` (cửa sổ ≤ 6 giờ, `window: "5h"`, nhãn "Phiên 5 giờ") và `seven_day` (cửa sổ ≥ 7 ngày, `window: "weekly"`, nhãn "Tuần"). `remainingPercent` = 100 − `usedPercent`; `resetTime` là RFC 3339 (rỗng khi cửa sổ đã reset). Notification `account/rateLimits/updated` cập nhật báo cáo và đẩy `quotas:update`. Không đăng nhập hoặc lỗi thì `groups` rỗng và `error` ghi lý do.

---

## 2. Session và lịch sử

### `GET /api/session?id=<sessionId>`

Alias: `GET /api/session/detail?id=<sessionId>`.

Trả `ConversationSession`: `id`, `title`, `createdAt`, `updatedAt`, `status`, `currentPhase`, `steps` (tối đa 100 bước gần nhất), `subagentLanes`, `lanesLoaded`, `filesTouched`, `selectedModel`, `contextTokens`, `contextModel`, và các trường khác. Thiếu `id` trả 400 (`{"error": "Missing session id"}`), không tìm thấy trả 404.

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
| `model` | string | `claude-cli:<model-id>` hoặc `agy:<model>`. |
| `images` | array | Tối đa 6 ảnh: `[{ "name", "mimeType", "dataBase64" }]`. Mỗi ảnh tối đa 20MB trước khi thu nhỏ. |

Phản hồi `ChatSendResponse`: `{ "ok", "conversationId", "projectPath", "error", "source" }`. `source` là `claude-cli` hoặc `agy`. HTTP 200 khi `ok`, 400 khi lỗi.

Lượt chat chạy bất đồng bộ. Tiến độ phát qua `chat:stream`; khi xong, `session:update` và `fileschange` được phát.

Ảnh được server nhận diện định dạng từ nội dung (PNG/JPEG/WebP), thu nhỏ cạnh dài về 1568px, lưu vào `~/.local/share/muop-agent/uploads/`. Claude CLI nhận ảnh qua `stream-json`; agy nhận prompt có khối `[Ảnh đính kèm]` liệt kê đường dẫn file.

Nếu lượt lỗi khớp mẫu rate limit, server tự xếp lịch gửi lại (xem `retry:update`).

### `POST /api/chat/stop`

Body: `{ "conversationId": "..." }`. Dừng lượt đang chạy của conversation. Phản hồi: `{ "ok": true, "stopped": <bool> }`.

### `GET /api/chat/attachment`

Tải ảnh đính kèm trong lịch sử, hai cách:

- agy: `?path=<file>`, chỉ đọc trong thư mục uploads.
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

Gửi ngay lịch tự gửi lại đang chờ, không đợi hết giờ. Body: `{ "conversationId": "..." }`. Lượt được chạy nền, kết quả đi qua `session:update` và `retry:update` như lượt thường (lịch biến mất khỏi `retry:update` ngay khi gửi). Phản hồi:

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

### `GET /api/claude/extensions?path=<projectPath>`

Phản hồi `{ "ok", "items": [CustomAgentSpec] }`: skill, agent, command của Claude Code trong project.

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

### `POST /api/delegation/plan/verify-report`

Body `{planId, verdict, notes, failedTasks}`. Gửi sau khi thực hiện các bước trong `verify_requested`. `verdict` nhận `pass` hoặc `fail`. `notes` ghi kết quả kiểm chứng và `failedTasks` là mảng ID task trong kế hoạch. Khi `pass`, `failedTasks` phải rỗng và kế hoạch đóng. Khi `fail`, kế hoạch chuyển sang `needs_fix` để sửa tiếp, hoặc đóng với `unresolved` nếu đã hết số vòng kiểm chứng. Trả `{ok, plan}`.

### `POST /api/delegation/reply`

Body `{taskId, prompt, model?}`. Tiếp tục conversation của sub-agent cho task đã có worker. `model` tùy chọn, bỏ trống để giữ model hiện tại. Model mới phải thuộc cùng provider. Muốn đổi provider thì tạo task thay thế. Trả `{ok, task, status}`.

### Sự kiện và payload

Mỗi sự kiện gồm `{seq, parentConversationId, planId, kind, taskId, createdAt, payload}`. `createdAt` theo RFC 3339. `taskId` rỗng với sự kiện cấp kế hoạch hoặc khi task chưa có worker. `planId` có thể rỗng với task giao độc lập.

| `kind` | Các trường trong `payload` |
| --- | --- |
| `plan_approved` | `autoApproved`. |
| `plan_rejected` | `reason`. |
| `task_started` | `planTaskId`, `title`, `model`. Khi tiếp tục task có thêm `retriesUsed`. |
| `task_completed` | `planTaskId`, `title`, `model`, `summary`, `filesModified`, `durationSecs`, `reportParsed` và `report` gồm `status`, `summary`, `filesChanged`, `checks`, `issues`. |
| `task_failed` | `planTaskId`, `title`, `model`, `failureKind`, `error`, `fallbackHistory`, `partial: {summary, filesModified}`, `retriesUsed`, `maxTaskRetries`, `options` (có thể gồm `resume`, `replace`, `skip`, `cancel`), `suggestedModels` và `reportParsed` (boolean). Khi đọc được báo cáo, `reportParsed=true` và `report` là object gồm `status`, `summary`, `filesChanged`, `checks`, `issues` như trong `task_completed`. Khi báo cáo thiếu hoặc không hợp lệ, `reportParsed=false` và payload không có trường `report`. |
| `task_blocked` | `planTaskId`, `error` và `dependsOn` nếu bị chặn bởi task khác, hoặc `failureKind` nếu worker báo bị chặn. |
| `task_fallback` | `from`, `to` là hai model và `reason` là lý do đổi. |
| `task_cancelled` | `planTaskId`, `error`. Sự kiện từ worker có thêm `title`, `model`, `summary`. |
| `task_superseded` | `planTaskId`, `replacementPlanTaskId`. |
| `task_skipped` | `planTaskId`, `reason`, `unblockDependents`. |
| `decision_required` | `pending: [{planTaskId, taskId, failureKind, error}]` và `deadlineAt` (RFC 3339). |
| `verify_requested` | `round`, `maxVerifyRounds`, `tasks: [{planTaskId, title, status, summary, filesModified}]`, `filesModified`, `verificationSteps`, `failedTasks`. |
| `plan_closed` | `verdict` (`pass`, `unresolved`, `rejected`, `cancelled`), `notes`, `failedTasks`. |

Socket.IO phát `pm:event` với `{parentConversationId, event}` sau khi ghi sự kiện. Dùng REST để đọc lại sự kiện khi kết nối lại và xác nhận bằng `afterSeq`.

### Vòng lặp MCP

Sau `delegate_submit_plan` hoặc sau khi kế hoạch được duyệt, gọi `pm_next_event({parentConversationId, afterSeq, timeoutSecs})`. Tool mặc định chờ 25 giây và kẹp `timeoutSecs` trong khoảng 1–25 giây. Xử lý hết lô rồi gọi lại với `afterSeq = nextSeq`. Nếu `suggestion="yield"` trước khi kế hoạch đóng, kết thúc lượt bằng một dòng trạng thái để server đánh thức khi có sự kiện. Các lần `idle=true` còn lại thì gọi lại ngay và giữ im lặng. Khi nhận `plan_closed`, xác nhận lô với `afterSeq = nextSeq` và `timeoutSecs=1` rồi gửi tổng kết cho người dùng.

`pm_add_task`, `pm_skip_task`, `pm_report_verification` và `delegate_reply` dùng cùng tham số với các body REST tương ứng. Tiếp tục gọi `pm_next_event` sau khi xử lý task hoặc gửi kết quả kiểm chứng.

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

### `GET /api/conversation/model?id=<conversationId>`

Trả `{ "conversationId", "model" }`. Thiếu `id` trả 400.

### `POST /api/conversation/model`

Body `{ "conversationId", "model" }`. Phản hồi `{ "ok", "conversationId", "model" }`. Thiếu một trong hai trả 400; lưu lỗi trả 500.

### `POST /api/model/context-limit`

Sửa tay giới hạn context của một model. Body `{ "model": "claude-cli:...", "limit": 1000000 }` (`limit` > 0). Lưu với nguồn `manual`, không bị quét ghi đè. Phản hồi `{ "ok", "model", "limit" }`.

---

## 10. File trên server

Đường dẫn là đường dẫn tuyệt đối trên máy server. Các endpoint này không có kiểm tra giới hạn thư mục riêng.

### `GET /api/files/list?path=<dir>&showHidden=<bool>`

> Giữ cho client cũ. App không còn dùng endpoint này để duyệt thư mục: dùng `POST /api/sftp/local` + `/api/sftp/list` (xem mục 20).

Phản hồi `ServerDirListResponse`: `{ "ok", "currentPath", "parentPath", "entries": [ServerFileEntry], "error" }`. `ServerFileEntry`: `name`, `path`, `isDir`, `size`, `modifiedAt`, `permissions`.

### `GET /api/files/read?path=<file>`

Phản hồi `ServerFileReadResponse`: `{ "ok", "path", "name", "size", "isBinary", "isImage", "content", "gitDiff", "error" }`.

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
  "sshHostId": 0
}
```

- `login_terminal`: đang có terminal chạy `agy` (`sshSessionId`) để người dùng đăng nhập; dùng socket `ssh:attach` để hiện terminal.
- Mã Google dán vào app đi qua `POST /api/agy/auth/login/submit`. Mã trống, có khoảng trắng hoặc không có terminal thì `ok: false`, phase giữ nguyên.

| Method | Path | Ghi chú |
| :--- | :--- | :--- |
| GET | `/api/agy/auth/status` | Trạng thái hiện tại (`AgyAuthEvent`). |
| POST | `/api/agy/auth/check` | Kiểm tra đã đăng nhập chưa; nếu đang có terminal và đã vào màn chat thì kết thúc luồng. |
| POST | `/api/agy/auth/logout` | Đăng xuất qua RPC `AuthLogout` của hub do server quản lý (không còn TUI). |
| POST | `/api/agy/auth/login/start` | Mở terminal đăng nhập. Bị từ chối nếu đã đăng nhập. |
| POST | `/api/agy/auth/login/submit` | Body `{ "code": "..." }`. Ghi mã vào terminal đăng nhập. |
| POST | `/api/agy/auth/login/cancel` | Đóng terminal, phase `cancelled`. |

Trạng thái đăng nhập không dùng hub; dùng `agy models` và log agy. Luồng đăng nhập và các phase chi tiết nằm trong `AGENTS.md` mục 8.6l.

---

## 12. Đăng nhập Claude Code

`ClaudeAuthResponse`: `{ "ok", "loggedIn", "email", "subscriptionType", "loginUrl", "error" }`. `loginUrl` là link Anthropic đang chờ mã xác thực (rỗng nếu không có phiên đăng nhập).

| Method | Path | Ghi chú |
| :--- | :--- | :--- |
| GET | `/api/claude/auth/status` | Trạng thái đăng nhập. |
| POST | `/api/claude/auth/logout` | Đăng xuất. |
| POST | `/api/claude/auth/login/start` | Alias: `/api/claude/auth/start`. |
| POST | `/api/claude/auth/login/submit` | Alias: `/api/claude/auth/submit`. Body `{ "code": "..." }`. |
| POST | `/api/claude/auth/login/cancel` | Alias: `/api/claude/auth/cancel`. |

---

## 12b. Đăng nhập Codex

`CodexAuthEvent`: `{ "ok", "phase", "loggedIn", "email", "planType", "loginUrl", "error" }`. `phase`: `idle | logged_out | waiting_login | logged_in | cancelled | failed`. Lỗi nghiệp vụ nằm trong `phase`/`error` với HTTP 200 (`ok: false` khi `phase` là `failed`). `loginUrl` là link ChatGPT đang chờ trình duyệt (rỗng nếu không có lần đăng nhập).

Trạng thái đọc bằng `account/read` của `codex app-server`. Đăng nhập ChatGPT: server gọi `account/login/start` rồi trả link; khi người dùng hoàn tất trên trình duyệt, app-server gửi notification `account/login/completed` và server đẩy `codex:auth:update` cùng `quotas:update`. Đăng nhập thành công thì server làm mới danh sách model `codex:*`. Đăng xuất xóa danh sách model và quota Codex đã lưu.

| Method | Path | Ghi chú |
| :--- | :--- | :--- |
| GET | `/api/codex/auth/status` | Trạng thái, email và gói (`account/read`). |
| POST | `/api/codex/auth/login/start` | Alias: `/api/codex/auth/start`. Trả `loginUrl`. |
| POST | `/api/codex/auth/login/cancel` | Alias: `/api/codex/auth/cancel`. Gọi `account/login/cancel`. |
| POST | `/api/codex/auth/logout` | Gọi `account/logout`. Xóa model và quota Codex đã lưu. |

Model `codex:*` xuất hiện trong `GET /api/meta` (và `modelLabels`) chỉ khi đã đăng nhập. Id có dạng `codex:<model>-<mức suy luận>`, lấy từ `model/list` (mỗi mức suy luận trong `supportedReasoningEfforts` là một id; model ẩn bỏ qua). Danh sách cache 10 phút.

Công cụ `codex` được kiểm tra trong `GET /api/setup/status` (mục `tools`, nhóm `cli`) và chọn bằng `setup:select` / `POST /api/setup/select` cùng `agy` và `claude`. Codex không tự cài: hiển thị gợi ý `npm i -g @openai/codex`.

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

Ngay khi kết nối, server gửi: `retry:update`, `screen:status`, `setup:update`, `agy:auth:update`, `claude:auth:update`, `codex:auth:update`, và `quotas:update` (quota hiện tại). Client mới nên gọi `request-sessions`, `request-meta`, `request-streams` ngay sau khi kết nối (và sau khi kết nối lại).

### 17.1. Client gửi (có ack)

| Event | Payload | Ack / phản hồi |
| :--- | :--- | :--- |
| `request-sessions` | | Server phát `sessions:list`. |
| `request-meta` | | Server phát `meta:update`. |
| `request-streams` | | Server phát `streams:update`. |
| `request-screen-status` | | Server phát `screen:status`. |
| `chat:send` | `ChatSendRequest` (như REST) | `ChatSendResponse`. |
| `chat:stop` | `{ "conversationId" }` | `{ "ok": true, "stopped": <bool> }`. |
| `join-conversation` | `{ "conversationId" }` | Phát `joined-conversation`; vào room `conv:<id>` để nhận `fileschange`. |
| `leave-conversation` | `{ "conversationId" }` | Rời room. |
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
| `claude:auth:status` | | `ClaudeAuthResponse`. |
| `claude:auth:start` | | `ClaudeAuthResponse`. |
| `claude:auth:submit` | `{ "code" }` | `ClaudeAuthResponse`. |
| `claude:auth:cancel` | | `ClaudeAuthResponse`. |
| `claude:auth:logout` | | `ClaudeAuthResponse`. |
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
| `streams:update` | Sau `request-streams`, và khi danh sách lượt đang chạy đổi | `{ "activeStreams": { <id>: ChatTurnStreamState } }`. |
| `chat:stream` | Trong lượt chat | `ChatTurnStreamState`: `conversationId`, `projectPath`, `userPrompt`, `streamingText`, `thinkingText`, `isRunning`, `activeStepType`, `startedAt`, `error`. |
| `session:update` | Một conversation thay đổi | `ConversationSession` đầy đủ của conversation đó. |
| `session:removed` | Conversation bị xóa khỏi đĩa | `{ "id" }`. |
| `fileschange` | File trong conversation thay đổi (phát vào room `conv:<id>`) | Dữ liệu thay đổi file của conversation. |
| `joined-conversation` | Sau `join-conversation` | `{ "ok": true, "conversationId" }`. |
| `projects:update` | Danh sách project thay đổi | Mảng `ProjectWorkspace`. |
| `quotas:update` | Số liệu quota đổi (và khi kết nối) | `QuotaSnapshot`: `{ "agy": QuotaReport, "claude": QuotaReport, "codex": QuotaReport }` (mục 1). `codex` chỉ có khi server đã có báo cáo Codex (sau `GET /api/quota*`, notification `account/rateLimits/updated`, hoặc đăng nhập/đăng xuất Codex). Watcher quota của chat chưa gộp Codex nên các lần phát đó không có `codex`. Client tải lại quota khi nhận. |
| `codex:auth:update` | Khi kết nối và khi trạng thái đăng nhập Codex đổi (chỉ phát khi nội dung đổi) | `CodexAuthEvent` (mục 12b). Ack của `codex:auth:status`, `codex:auth:start`, `codex:auth:cancel`, `codex:auth:logout` cùng dạng. |
| `schedule:update` | Khi kết nối và mỗi lần lịch hẹn giờ đổi | Mảng `ScheduledSendDto` (xem `POST /api/chat/schedule`), sớm nhất trước. |
| `schedule:result` | Khi máy chủ gửi xong một tin hẹn giờ | `{ id, conversationId, ok, error }`. |
| `retry:decision:update` | Khi kết nối và mỗi lần quyết định chờ xác nhận đổi (auto retry tắt, lượt bị giới hạn) | Mảng `RetryDecisionDto`: `conversationId`, `provider`, `reason` (lỗi gốc), `attempt`, `maxAttempts`, `createdAt` (RFC3339). Lưu trong SQLite nên còn sau khi khởi động lại. |
| `retry:update` | Khi kết nối và mỗi lần lịch tự gửi lại đổi | Mảng `PendingRetryDto`: `conversationId`, `provider`, `reason`, `retryAt` (RFC3339 UTC), `attempt`, `maxAttempts`, `waitSource` (`quota`/`message`/`interval`), `waitDetail`, `resetAt` (RFC3339, chỉ khi `quota`). |
| `ai-question:answered` | Sau khi trả lời câu hỏi AI | `AIQuestion` đã trả lời. |
| `pm:event` | Sau khi ghi sự kiện điều phối PM | `{ parentConversationId, event }` (mục 6b). |
| `screen:status` | Khi kết nối, sau `request-screen-status`, khi trạng thái quay màn hình đổi | Trạng thái quay màn hình (có `viewerUrl` là trang xem trên web app khi đang bật). |
| `setup:update` | Khi kết nối và khi tiến trình cài đổi | `SetupStatus`, kèm `job.log` 300 dòng cuối. |
| `agy:auth:update` | Khi kết nối và khi trạng thái đăng nhập agy đổi (chỉ phát khi nội dung đổi) | `AgyAuthEvent`. |
| `claude:auth:update` | Khi kết nối và khi trạng thái đăng nhập Claude đổi | `ClaudeAuthResponse`. |
| `ssh:data` | Đầu ra terminal SSH | `{ sessionId, data (base64) }`, phát vào room `ssh:<sessionId>`. |
| `ssh:closed` | Phiên terminal kết thúc | `{ sessionId, exitCode }`. |
| `ssh:password:request` | Prompt mật khẩu trên PTY cần người dùng nhập (ssh chưa có mật khẩu lưu, hoặc sudo trên "Máy này") | `{ sessionId, hostId, hostName, wrong, kind }`. `kind`: `ssh` \| `sudo`. `wrong: true` = lần trước bị từ chối. Phát vào room `ssh:<sessionId>`. |
| `docker:logs:data` | Có dòng log mới | `{ streamId, lines: [...] }`, gom theo lô 150ms hoặc 80 dòng. |
| `docker:logs:end` | Luồng log kết thúc | `{ streamId, exitCode }`. |
| `explore:update` | Nội dung thư mục đang xem đổi (tạo, xóa, đổi tên, sửa file trực tiếp trong thư mục). Gom trong 300ms, chỉ phát vào room của thư mục đó | `{ room, path }`: `path` là đường dẫn tuyệt đối đã giải symlink. Client nạp lại thư mục đó. |

### 17.3. Lưu ý

- Socket.IO tách mảng cấp cao nhất của một event thành nhiều đối số. Vì vậy `sessions:list` được bọc trong object; `projects:update` vẫn là mảng, client đọc mọi đối số để ghép lại.
- `chat:send` ghi lại ack `ChatSendResponse`, còn `chat:stream` là luồng tiến độ. Trạng thái các lượt đang chạy lấy từ `streams:update`, không suy ra từ `chat:stream` đã nhận trước đó.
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

---

## 18. Bridge (máy B điều khiển máy A)

Server máy B kết nối tới server máy A để gửi lệnh tới agent đang chạy trên A và nhận sự kiện của A. Mã nguồn: `server/src/bridge/` (kết nối, giao thức Socket.IO tối thiểu), `server/src/api/bridge.rs` (REST). Chỉ dùng WebSocket; chưa có xác thực (chỉ dùng trong LAN/VPN tin cậy).

Địa chỉ máy A lưu trong bảng `app_settings` (cột `key` = `bridge_peer_url`, `value` = `http://IP:8787`) của DB `~/.local/share/muop-agent/muop-agent.db` (`$HOME` của user chạy server). Đặt hoặc đổi bằng `POST /api/bridge/peer` (xem 18.1), không cần sửa DB tay. Server tự kết nối lại khi khởi động và khi mất kết nối (backoff 1 → 30 giây).

### 18.1. REST trên máy B

| Route | Body | Phản hồi |
| :--- | :--- | :--- |
| `GET /api/bridge/status` | | `{ url, connected, error }` |
| `POST /api/bridge/peer` | `{ "url": "http://IP:8787" }` (rỗng để ngắt) | Trạng thái mới. Chỉ nhận `http://`. |
| `POST /api/bridge/send` | Như `POST /api/chat/send` của A (`prompt`, `conversationId`, `projectPath`, `model`, `images`) | Ack của A (`ChatSendResponse`). Tự gắn `remoteProject` (xem mục 19.2); A mount `projectPath` của B về A và chạy agent trên đó. |
| `POST /api/bridge/continue` | `{ "conversationId", "prompt", "projectPath", "model", "agentName", "images" }` | Gọi model trên máy A tiếp tục thực thi conversation đang có trên B: lần đầu tự chèn ngữ cảnh tóm tắt (và link `/api/session/share`), các lượt sau nối tiếp conversation liên kết trên A; phản hồi giữ `conversationId` là id cục bộ của B. |
| `GET /api/bridge/attachment` | Query như `/api/chat/attachment` (`path` hoặc `cid`, `uuid`, `i`) | Proxy ảnh đính kèm của lượt chạy trên máy A. |
| `POST /api/bridge/stop` | `{ "conversationId" }` | Ack của A (`chat:stop`). |
| `POST /api/bridge/respond` | Như `POST /api/claude/respond` của A | Proxy phản hồi của A. |
| `GET /api/bridge/meta` | | Proxy `GET /api/meta` của A: `availableModels`, `modelLabels`, `hostname`. Lỗi kết nối: 502. |
| `GET /api/bridge/quota?provider=<agy\|claude>` | | Proxy quota của A cho một provider. Provider khác: 400. |
| `GET /api/bridge/sessions` | | Proxy `GET /api/sessions` của A (`{sessions: [...]}`, dạng summary). |
| `GET /api/bridge/session?id=<id>` | | Proxy `GET /api/session?id=` của A (đầy đủ steps). `id` kiểm tra như `pending`: khác là 400. |
| `GET /api/bridge/pending?conversationId=<id>` | | Proxy `GET /api/claude/pending?id=` của A: `{ok, conversationId, pending}`, `pending` là `null` khi không có tương tác chờ. `conversationId` chỉ nhận chữ, số, `-`, `_` (khác: 400). |
Lỗi kết nối tới A trả HTTP 503 (`send`, `stop`) hoặc 502 (`respond`) kèm `{ ok: false, error }`. Lỗi nghiệp vụ của A (ví dụ 409 khi tương tác không còn chờ) được trả nguyên trong body.

`send` gửi `prompt` nguyên văn, không thêm nhãn nguồn.

**Trả lời agy:** không có route riêng. `POST /api/ai-questions/answer` của A chỉ cập nhật trạng thái hiển thị và không gửi gì tới tiến trình agy. Muốn agent nhận câu trả lời, gửi lượt mới bằng `POST /api/bridge/send` với `conversationId` của conversation đó.

### 18.2. Sự kiện trên máy B

Các sự kiện của A được chuyển tiếp với tiền tố `bridge:`: `bridge:chat:stream`, `bridge:session:update`, `bridge:streams:update`, `bridge:ai-question:answered`, `bridge:retry:update`, `bridge:quotas:update`. Không chuyển `sessions:list` và `meta:update` (payload hàng trăm KB).

`bridge:status` (`{ url, connected, error }`) phát khi trạng thái kết nối đổi.

### 18.3. Ghi chú kỹ thuật

- Client Socket.IO tự viết trên `tokio-tungstenite`, không dùng `rust_socketio` 0.6: đã kiểm chứng với server này, bản đó không nhận được payload lớn qua polling và không nhận được gì qua WebSocket (spike ngoài repo).
- Lệnh gửi tới A dùng ack với thời hạn 30 giây. Khi chưa kết nối, lệnh bị từ chối ngay (không xếp hàng).

---

## 19. Đọc/ghi file qua API (`/api/fs/*`)

Hai phần: (a) `/api/fs/*` là API đọc/ghi file trong hệ sinh thái, mã nguồn `server/src/api/fsops.rs`; (b) mount project của máy khác về máy này qua FUSE, mã nguồn `server/src/fsmount/` (mục 19.2 đến 19.4).

### 19.0. Đăng ký máy chính (`POST /api/fsmount/register`)

Khi máy chính thêm máy này vào cầu nối (`POST /api/bridge/peer`), máy chính gửi `{urls, projectPath, originHost}` tới đây. Máy này kiểm tra FUSE và kết nối tới máy chính (stat thư mục gốc hệ sinh thái của máy chính). Không mount gì. Trả `{ok, origin}`, hoặc 503 với `error`. Máy chính trả thêm `registered` và `registerError` trong phản hồi `POST /api/bridge/peer`.

### 19.1. Route `/api/fs/*`

**Phạm vi:** mọi `path` phải là đường dẫn tuyệt đối. Không còn giới hạn theo thư mục project hay điểm mount: đọc, ghi, xóa, đổi tên có thể tác động tới bất kỳ đường dẫn nào mà user server có quyền. Symlink được giải theo đích khi đọc và ghi; xóa hoặc đổi tên symlink xử lý chính symlink, không theo vào đích.

**Không có xác thực** (đồng nhất với các endpoint khác trong LAN). Server chỉ dành cho chạy local; ai truy cập được cổng 8787 đọc, ghi và xóa được file mà user server có quyền.

| Route | Tham số / body | Phản hồi |
| :--- | :--- | :--- |
| `GET /api/fs/stat?path=` | | `{ok, path, name, isDir, size, mtime, mode}` |
| `GET /api/fs/list?path=` | | `{ok, path, entries: [{name, isDir, size, mtime, mode}]}` (sắp theo tên) |
| `GET /api/fs/read?path=&offset=&length=` | `length` tối đa 16MB mỗi lần | Nhị phân. Header `X-Fs-Size` (kích thước tệp), `X-Fs-Eof` (`true` khi đã tới cuối) |
| `PUT /api/fs/write?path=` | body = nội dung tệp (nhị phân) | `{ok, path, size}`. Ghi tệp tạm rồi đổi tên, giữ quyền truy cập cũ |
| `PUT /api/fs/patch?path=&truncate=` | body = các khung ghi: mỗi khung là `offset` (u64 LE), `length` (u32 LE), rồi dữ liệu | `{ok, size}`. Ghi từng đoạn tại chỗ (giữ inode và quyền), tạo file nếu chưa có. `truncate` đặt kích thước trước khi ghi. Máy nhận dùng cho việc đẩy các đoạn đã đổi, không gửi lại cả file |
| `POST /api/fs/mkdir` | `{path}` | `{ok, path}` |
| `POST /api/fs/delete` | `{path, recursive}` | `{ok, path}`. `recursive=false` với thư mục chưa rỗng: `409 not_empty` |
| `POST /api/fs/rename` | `{from, to, overwrite}` | `{ok, from, to}`. `overwrite=true` thay thế đích nếu là tệp (ngữ nghĩa POSIX); đích là thư mục luôn bị từ chối |

**Lỗi:** `{ok: false, code, error}` với mã HTTP: `400` (`invalid`, `is_dir`, `not_dir`), `404` (`not_found`), `409` (`exists`, `not_empty`), `500` (`io`). Mã `outside_root` không còn được trả về.

Ví dụ:
```bash
curl "http://192.168.31.96:8787/api/fs/list?path=/home/john/Documents/muop-ecosystem/muop-agent"
curl -X PUT "http://192.168.31.96:8787/api/fs/write?path=/home/john/Documents/muop-ecosystem/muop-agent/a.txt" --data-binary "hello"
```

### 19.2. Chạy agent trên project của máy khác (không cần cấu hình)

Máy B chỉ cần biết địa chỉ máy A trong cầu nối (mục 18). Khi B gửi lượt chat qua `POST /api/bridge/send`, B tự gắn vào lượt chat:

```json
"remoteProject": {
  "urls": ["http://192.168.31.96:8787", "http://127.0.0.1:8787"],
  "projectPath": "/home/john/Documents/muop-ecosystem/muop-agent",
  "originHost": "ASRock-X99-Taichi-Server"
}
```

`urls` là các địa chỉ của B (IP LAN trước, loopback sau). `ChatSendRequest` của A nhận trường này (`remote_project`, không bắt buộc). Khi có trường này, A làm như sau trước khi chạy agent:

1. Kiểm tra FUSE: cần `/dev/fuse` và `fusermount3` (gói `fuse3`). Thiếu thì lượt chat lỗi với thông báo rõ.
2. Chọn địa chỉ: ưu tiên địa chỉ cùng dải `/24` với A, các địa chỉ còn lại giữ thứ tự. Thăm dò `GET /api/fs/stat?path=<projectPath>` (timeout 3 giây). Máy B đáp nhưng từ chối project (không tồn tại, nằm ngoài phạm vi) thì báo lỗi ngay, không thử địa chỉ khác.
3. Mount: điểm mount là `$HOME/.local/share/muop-agent/mounts/<mã>` với `<mã>` là FNV-1a 64 bit của `originHost` + `projectPath`. Nếu đã có mount sống tới cùng máy gửi thì dùng lại. Mount cũ (máy gửi đổi địa chỉ, phiên chết) được gỡ bằng `fusermount3 -uz` rồi mount lại.
4. `projectPath` của lượt chat được thay bằng điểm mount. Agent chạy trong điểm mount, mọi thao tác đọc/ghi đi qua `/api/fs/*` của máy gửi và ghi thẳng vào project của máy gửi.

Route `POST /api/fsmount/ensure` chạy đúng bước 1 đến 3 với body là `remoteProject` và trả `{ok, mountPoint, origin}`. Dùng để kiểm tra thủ công; lỗi trả 503 kèm `error`.

| Tình huống | Kết quả |
| :--- | :--- |
| Lượt chat không có `remoteProject` | Chạy trên chính máy này, như cũ |
| Không có `/dev/fuse` hoặc `fusermount3` | Lượt chat `ok:false`, `error` nêu cách cài `fuse3` |
| Không địa chỉ nào trả lời | `ok:false`, `error` liệt kê số địa chỉ đã thử |
| `projectPath` không tồn tại trên máy gửi | `ok:false`, `error` lấy từ máy gửi (ví dụ `không tìm thấy`) |
| Tự gửi lại sau rate limit | Dùng luôn điểm mount đã phân giải, không mount lại theo đường dẫn của máy gửi |

### 19.3. Hành vi của mount

- Đọc: mỗi lần `read` gọi `GET /api/fs/read` theo đoạn. Thuộc tính cache 1 giây.
- Đọc file chỉ đọc nhỏ (tối đa 64MB): nội dung được tải một lần lúc mở, các lần đọc sau dùng bộ đệm.
- Ghi: các đoạn đã ghi được giữ trong bộ nhớ và chỉ đẩy phần đã đổi bằng `PUT /api/fs/patch` khi `flush`/`fsync`/`close` (hoặc khi phần chờ vượt 16MB). Mở với `O_TRUNC` thì cắt về 0 ngay. Giới hạn 512MB mỗi file (`EFBIG` nếu vượt).
- Đổi tên: `POST /api/fs/rename` với `overwrite=true`, trừ khi có `RENAME_NOREPLACE` (khi đó kiểm tra đích trước, có thì `EEXIST`). Các cờ khác như `RENAME_EXCHANGE` bị từ chối (`EINVAL`).
- Thư mục và xóa: `mkdir`, `delete` (xóa thư mục chưa rỗng bị `ENOTEMPTY`), `unlink` trên thư mục bị `EISDIR`.
- Mã lỗi từ máy gửi được đổi sang errno: `not_found` → `ENOENT`, `exists` → `EEXIST`, `not_empty` → `ENOTEMPTY`, `is_dir` → `EISDIR`, `not_dir` → `ENOTDIR`, còn lại (kể cả mất kết nối) → `EIO`.
- Quyền: mount dùng `default_permissions`, kernel kiểm tra quyền theo mode trả về từ máy gửi. `chmod`/`chown` được chấp nhận nhưng không gửi lên máy gửi.
- Truy cập: ACL `owner`, chỉ user chạy server truy cập được mount (không cần `allow_other` hay sửa `/etc/fuse.conf`).
- Không có `AutoUnmount`: khi server thoát đột ngột, mount sót ở trạng thái `ENOTCONN` cho tới lần `POST /api/fsmount/ensure` hoặc lượt chat kế tiếp dọn nó.
- Khi máy gửi mất kết nối giữa chừng, thao tác trả `EIO`. Phiên mount được giữ cho tới khi có địa chỉ/project khác hoặc server thoát.

### 19.4. Giới hạn đã biết

- Không có xác thực (LAN tin cậy), giống mọi endpoint khác.
- Không hỗ trợ xattr, nên `sed -i` có thể in cảnh báo `preserving permissions ... No data available`; lệnh vẫn thành công. Quyền file mới tạo bằng `sed -i`/`mv` là quyền mặc định (0644), không giữ quyền file đích.
- Tệp rất lớn ghi qua mount sẽ tốn RAM của máy nhận (cả file được đệm).
- Lệnh git chạy trong điểm mount (ví dụ `git status` của agent) có thể ghi vào `.git` của máy gửi qua mount (đã thấy thư mục `.git` bị đổi thời gian sau lượt chạy thử).

---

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

Route mới, phục vụ tool MCP `verify_*` của máy này và cũng là đích khi project là điểm mount (máy phụ chuyển sang máy gốc). Lỗi nghiệp vụ nằm trong JSON `{ok:false, error}`, HTTP 200. Lệnh chạy không do client truyền vào: máy chủ suy ra từ manifest của project và từ chối nếu manifest khác git HEAD.

- `POST /api/verify/start` `{projectPath}` → `{ok, jobId, steps:[{stage, dir, command, state, exitCode}]}`. Mã job có dạng `<địa chỉ máy gốc>#<id>` khi project là mount.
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

## 23. Bàn giao khi đổi provider trong cùng conversation

Khi model được chọn khác provider với conversation đang mở (Claude ↔ agy), app gửi lượt qua `POST /api/chat/handoff` thay vì `chat/send`. Cùng provider thì vẫn dùng `chat/send` (đổi model theo từng lượt).

- `POST /api/chat/handoff` `{conversationId, prompt, projectPath, model, agentName, images, clientMessageId}` → `{ok, conversationId, projectPath, source, error}`. `conversationId` trả về là conversation đích; app chuyển sang đó (như lượt tạo conversation mới). Lỗi trả HTTP 400 với `error` tiếng Việt.
- Lần đầu sang provider đó: tạo conversation đích, prompt kèm ngữ cảnh của conversation nguồn (`build_handoff_prompt`, lược theo ngân sách, có link trang chi tiết).
- Các lần sau: tiếp tục đúng conversation đích đã liên kết, chỉ kèm các bước mới của nguồn kể từ mốc `src_synced_step` (`build_delta_prompt`).
- Liên kết lưu trong bảng `local_handoffs(src_conversation_id, target_provider, target_conversation_id, src_synced_step)`. Mỗi lần bàn giao tạo hai dòng (nguồn → đích và đích → nguồn); mỗi chiều có mốc riêng.
- Chờ conversation đích: lượt được gắn mã `handoff:<mã app>`; `TurnCtx::register` báo conversation id khi lộ ra (`chat::handoff::on_conversation_known`), tối đa 60 giây.

Đã kiểm chứng (2026-12-18, máy thật): Claude → agy tạo conversation mới, lịch sử đích chỉ có prompt gốc (ngữ cảnh đã lọc) và câu trả lời; agy → Claude đi vào conversation Claude đã liên kết; hai dòng liên kết đều được ghi đúng mốc.

### 23.1. Chuỗi conversation (thread): chỉ hiện root, lượt tiếp diễn bên trong

Bàn giao tạo một **chuỗi** trên bảng `conversation_threads(conversation_id, thread_id, provider, is_active, created_at)`:

- **Root** (`conversation_id == thread_id`) là conversation người dùng mở khi bắt đầu. Đây là conversation duy nhất hiện trong danh sách; các thành viên khác bị ẩn khỏi `GET /api/sessions`, `sessions:list` và `session:update` của chính chúng.
- **Thành viên đang hoạt động** (`is_active`) là conversation nhận lượt gửi tiếp theo. Liên kết bàn giao gần nhất quyết định thành viên này (`updated_at`, hòa thì `src_synced_step` lớn hơn thắng).
- Mọi lượt gửi tới conversation thuộc chuỗi (`chat/send`, `chat:send`, lịch hẹn giờ, gửi lại khi bị giới hạn) đi qua `handoff::send_routed`:
  - Cùng provider với thành viên đang hoạt động: gửi thẳng vào thành viên đó.
  - Khác provider: bàn giao từ thành viên đang hoạt động sang thành viên của provider mới (tái dùng liên kết có sẵn, chỉ kèm delta), rồi đặt thành viên mới làm đang hoạt động.
  - Response luôn trả `conversationId` là **root** và `source` là provider của root, nên giao diện không đổi conversation.
- **Chi tiết root** (`GET /api/session`, `session:update`, `fileschange`) gộp steps của mọi thành viên theo `createdAt`. Lượt đang chạy trên thành viên được phát dưới id của root (`chat:stream`, `streams:update`, `activeStreams`), nên nút Dừng gửi id root vẫn dừng đúng lượt (`stop_chat_turn` dừng mọi thành viên của chuỗi).
- **Dựng chuỗi cũ**: khi bảng `conversation_threads` còn trống, lúc khởi động (`chat::thread::backfill`) các cặp `local_handoffs` được gom thành chuỗi. Root là conversation tạo sớm nhất; thành viên đang hoạt động theo liên kết gần nhất.

Giới hạn:
- Phân trang lịch sử của chuỗi dùng `before_at` (xem mục `/api/session/steps`) và đọc đủ lịch sử của mọi thành viên. Chi tiết (`GET /api/session`) vẫn chỉ gộp phần đuôi của mỗi thành viên (khoảng 100–150 bước); phần cũ hơn được tải khi cuộn lên.
- Chia sẻ (`/api/session/share`) vẫn chỉ đọc steps của root, chưa gộp thành viên.
- Hàng đợi tin nhắn (`steer`/`followUp`) và tin của máy phụ chưa đi qua chuỗi.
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
