# Kế hoạch đồng bộ luồng chat với extension Claude Code và Antigravity

Tài liệu này so sánh luồng chat của muop-agent (`server/src/chat/`) với hai extension VS Code đã cài trên máy:

- **Claude Code** `anthropic.claude-code-2.1.341-linux-x64`: spawn CLI native `resources/native-binary/claude` (2.1.341).
- **Antigravity** `google.google-antigravity-1.14.0`: chỉ spawn hub (`agy --hub …`) và mở iframe. Phần chat nằm trong iframe/hub, không nằm trong bundle extension.

Mỗi mục có trạng thái:
- **[VERIFIED]**: đã kiểm chứng bằng chạy thật (script trong `/tmp/claude-exp-script`, không nằm trong repo).
- **[CODE]**: suy ra từ đọc code, chưa chạy lại.
- **[TODO-LIVE]**: cần lượt thật để kiểm chứng (tốn quota).

---

## 1. Claude Code: so sánh giao thức

| # | Hạng mục | Extension (2.1.341) | muop-agent | Lệch | Trạng thái |
|---|---|---|---|---|---|
| C1 | Cờ spawn | `--output-format stream-json --verbose --input-format stream-json` + `--include-partial-messages` (khi có stream) + `--permission-prompt-tool=stdio` (khi có canUseTool) | Đủ các cờ trên (`chat/args.rs:46-62`) | Không | [CODE] |
| C2 | Quyền tool | Mặc định HỎI người dùng qua `control_request` `can_use_tool` | Không hỏi: `--dangerously-skip-permissions` (`chat/args.rs:69`); ở plan mode thì `--permission-mode plan` và **từ chối mọi tool** trừ `AskUserQuestion` (`chat/start.rs:100-102`) | Có chủ đích, nhưng khác | [CODE] |
| C3 | Handshake | Gửi `control_request` `initialize` ngay khi spawn | Không gửi (chỉ `claude/code/control.rs` gửi cho truy vấn model/usage) | Lệch | [VERIFIED] CLI chạy được không cần initialize; cần quyết định có gửi không |
| C4 | Định dạng dòng user (stdin) | `{type:"user", message:{role:"user",content}, uuid, session_id, parent_tool_use_id:null}` | `{type:"user", message:{role:"user",content}}` (`chat/attachments.rs:154-157`) | Thiếu trường | [VERIFIED] probe gửi đủ trường, chạy đúng; bản muop thiếu chưa kiểm chứng |
| C5 | Dừng lượt | `control_request` `{subtype:"interrupt"}`. CLI trả `control_response` `success` (kèm `still_queued`), ghi `[Request interrupted by user]` vào transcript để đóng `tool_use`, phát `result` và **tiến trình vẫn sống** | SIGTERM/SIGKILL cả nhóm tiến trình (`chat/finish.rs:174-204`), `clear_channel`, lượt sau `--resume` | Lệch lớn | [VERIFIED] interrupt hoạt động; [CODE] kill có thể để `tool_use` mồ côi, cần kiểm chứng khi resume |
| C6 | `result` khi bị dừng | `is_error:true`, `subtype:"error_during_execution"`, `terminal_reason:"aborted_streaming"` | `is_error` → `result_error = "Claude Code CLI báo lỗi"` (`chat/events.rs:298-313`) → UI hiện lỗi sau khi dừng | Lệch | [VERIFIED] payload; [CODE] logic |
| C7 | Dòng kết thúc tiến trình | Không có: SDK coi tiến trình là dài hạn | `read_loop` thấy EOF → `finish_active("tiến trình Claude đã thoát…")` (`chat/claude_session.rs:406-407`) → ghi đè trạng thái "stopped" bằng "error" | Lệch | [CODE] |
| C8 | Hàng đợi tin nhắn khi đang chạy | CLI nhận tin nhắn khi lượt đang chạy, phát `command_lifecycle` `queued`; có `send_now` (kèm `interrupt`) và `cancel` (`change_queued_message`) | Từ chối: "Lượt trước vẫn đang chạy" (`chat/start.rs:312-323`) | Lệch lớn (UX) | [TODO-LIVE] xác nhận CLI có xếp hàng khi `-p`/stream-json |
| C9 | Sự kiện ngoài lượt | Hiển thị đầy đủ: task nền (`system/task_started`, `background_tasks_changed`), `result` có `num_turns:0` và `origin.kind:"task-notification"` | Bỏ qua khi không có lượt (`chat/claude_session.rs:279-282`) | Lệch | [VERIFIED] CLI phát `system/task_started` khi Bash `run_in_background`; [CODE] muop bỏ |
| C10 | Plan mode | `ExitPlanMode` đi qua `can_use_tool` để người dùng duyệt | Đã khớp: `ExitPlanMode` hiện thẻ kế hoạch; duyệt = `allow` + `setMode default` (session) trong cùng tiến trình; góp ý = `deny` với "Comments on the plan"; hủy/không góp ý = `deny` + ngắt lượt. `POST /api/chat/plan/answer` | Đã sửa, kiểm chứng live (haiku, 2026-12-22): duyệt → thực thi trong cùng tiến trình, lượt `completed`; góp ý → model trình lại kế hoạch trong cùng lượt | [VERIFIED live] |
| C11 | Stream token | `stream_event` theo `--include-partial-messages` | Đã xử lý (`chat/events.rs:142-208`) | Không | [CODE] |
| C12 | Trả lời câu hỏi | `can_use_tool` cho `AskUserQuestion`, trả `updatedInput` | Đã làm đúng (`chat/claude_channel.rs:159-173`, `try_answer`) | Không | [CODE] |
| C13 | Binary | Native 2.1.341 trong extension | `claude_bin()` chỉ dò PATH và `~/.local/bin` (`claude/code/cli.rs:5-12`). Máy này không có `claude` nào dùng được | Môi trường | [VERIFIED] |

### Kết quả thí nghiệm (Claude)

1. **Interrupt** (`/tmp/claude-exp-script/interrupt_probe.py`, haiku, lệnh Bash `sleep 25`):
   - `control_response` = `success`, `still_queued: []`.
   - Transcript có `user` với text `[Request interrupted by user]` (đóng `tool_use`).
   - `result`: `subtype: error_during_execution`, `is_error: true`, `terminal_reason: aborted_streaming`.
   - Tiến trình vẫn sống: lượt 2 trên cùng tiến trình trả lời đúng, không cần `--resume`.
2. **Hàng đợi** (`/tmp/claude-exp-script/queue_probe.py`): chưa có kết quả khi viết tài liệu này (lượt chờ quá lâu, không kill theo quy tắc của bạn).

---

## 2. Antigravity: so sánh luồng

| # | Hạng mục | Extension (1.14.0) | muop-agent | Lệch | Trạng thái |
|---|---|---|---|---|---|
| A1 | Spawn hub | `--hub --hub-port=N --app_data_dir=antigravity` (+`--csrf_token` nếu CLI < ngưỡng) | Khớp (AGENTS 8.14) | Không | [VERIFIED] (code ext và log) |
| A2 | Gửi prompt | Iframe/hub RPC. Bundle extension không chứa RPC chat | `StartCascade` + `SendUserCascadeMessage` (`chat/agy_cascade.rs:167-190`) | Không rõ phía ext | [CODE] |
| A3 | Stream | Reactive stream (`StreamCascadeReactiveUpdates`, `MessageDiff`) theo token | Poll 400 ms `GetCascadeTrajectorySteps`; văn bản chỉ đưa ra khi bước `DONE` (`agy_cascade.rs:486-492`) | Lệch lớn | [CODE] AGENTS 8.14 đã ghi nhận |
| A4 | Trả lời câu hỏi nhiều phần | Mỗi câu một đáp án | `answer_blocking` gửi toàn bộ văn bản vào câu đầu, các câu sau để trống (`agy_cascade.rs:197-221`) | Lỗi | [CODE] |
| A5 | Dừng | `CancelCascadeInvocation` | Đúng; nhưng sau đó `run()` gọi `finish_turn(ok=false)` với lỗi rỗng → trạng thái cuối là `error` thay vì `stopped` (`agy_cascade.rs:564`, `finish.rs:69-117`) | Lỗi | [CODE] |
| A6 | Gửi khi đang chạy | Chưa xác định từ bundle | `start_blocking` không kiểm tra lượt đang chạy | Chưa rõ | [TODO-LIVE] |
| A7 | Subagent | Không rõ từ bundle | Theo dõi subagent đang chạy, có grace 15 giây (`agy_cascade.rs:523-554`) | Chưa rõ | [TODO-LIVE] |

---

## 3. Checklist thực hiện

### Đợt A: lỗi đã xác định, sửa ngay (đang làm)

- [x] A-0 Đọc và đối chiếu cả hai extension, ghi bảng trên.
- [x] A-0b Kiểm chứng interrupt của Claude CLI (C5, C6).
- [x] **A-1 (C5, C6, C7)** Dừng lượt Claude bằng `control_request interrupt`, không kill tiến trình.
  - `chat/claude_session.rs::interrupt` ghi `interrupt` vào stdin, giữ tiến trình. Nếu lượt chưa kết thúc sau `INTERRUPT_WAIT` (10 giây) thì dừng nhóm tiến trình (dự phòng, chỉ khi vẫn là đúng lượt đó nhờ `turn_seq`).
  - `chat/finish.rs::stop_chat_turn` gọi `interrupt` trước, chỉ kill theo pid khi không có kênh Claude.
  - `chat/finish.rs::finish_turn` đọc `was_stopped` (trạng thái `stopped` đã đặt khi dừng): lượt kết thúc `stopped`, không lỗi, không hẹn gửi lại, không phân tích xác minh.
  - `terminate_turn_process(0)` bị bỏ qua: `kill -- -0` sẽ gửi tín hiệu tới chính nhóm của server.
  - Test: `interrupt_line_matches_extension_control_request`, `was_stopped_reads_only_the_stopped_marker`. **Chưa kiểm chứng end-to-end** trên server (xem mục Trạng thái).
- [x] **A-2 (C4)** Thêm `parent_tool_use_id: null` vào dòng user stdin (`chat/attachments.rs::claude_stream_input_line`). Dạng này đã kiểm chứng với CLI 2.1.341; `session_id`/`uuid` chưa thêm.
- [x] **A-3 (A4)** Trả lời câu hỏi nhiều phần của agy: `chat/agy_cascade.rs::writein_answers` lấy đúng đáp án theo câu khi tin nhắn có dòng `- <câu hỏi>: <đáp án>`; không có dòng nào khớp thì giữ hành vi cũ (toàn bộ vào câu đầu). Test: 3 ca mới, đều đạt.
- [x] **A-4 (A5)** Dừng agy không ghi đè `stopped` bằng `error`: cùng cơ chế `was_stopped` ở A-1 (cả `stop_turn` cascade và đường ACP đều đặt `stopped`).
- [x] `cargo fmt --check` sạch; `cargo test` 416 pass, 3 ignored (như trước); `make build-server` thành công, không có cảnh báo trong file đã sửa.
- [ ] Restart daemon và kiểm chứng live (chưa làm, xem Trạng thái).

### Đợt B: kiểm chứng bằng lượt thật (tốn quota, cần bạn đồng ý theo memory)

- [x] **B-1 (C8)** Xếp hàng tin nhắn khi lượt đang chạy. Kết quả (probe v2 không có MCP, `queue_probe_v2.py`): CLI nhận tin thứ hai khi đang chạy tool và gộp vào lượt hiện tại ở bước kế tiếp; chỉ có MỘT `result` (`num_turns: 2`). CLI ghi tin đó dưới dạng `queue-operation` (`remove`, `reason: absorbed_mid_turn`, có `content`), không phải dòng `user`. Đã sửa server: `chat/claude_session.rs::Lookup::Busy` và `queue_payload` ghi thẳng vào stdin thay vì báo lỗi (`chat/start.rs`). Scanner dựng bước USER_INPUT từ `queue-operation` (`claude/code/transcript_index.rs::build_queued_user_step`), `INDEX_VERSION` 3 → 4 để dựng lại chỉ mục. Đã kiểm chứng trên server thật: tin thứ hai ok, cùng PID, lượt kết thúc đúng, tin nhắn hiện trong lịch sử.
- [ ] Ghi chú: probe v1 (có MCP `muop-agent mcp` từ cấu hình Claude) treo hơn 17 phút, không kill theo quy tắc. Probe v2 (`--strict-mcp-config`, output không buffer) chạy xong trong 19 giây. Nghi ngờ MCP con là nguyên nhân treo, chưa kiểm chứng.
- [ ] **B-2 (A6)** Gửi tin agy khi cascade đang RUNNING: xem hub xếp hàng, từ chối hay ghi lẫn.
- [ ] **B-3 (C9)** Bash `run_in_background` hoàn tất sau `result`: muop có hiện được không.
- [x] **B-4 (C10)** Plan mode: `ExitPlanMode` bị từ chối có làm lượt dừng giữa chừng không. Đã kiểm chứng live: góp ý có nội dung không ngắt lượt (model trình lại kế hoạch trong cùng lượt); không góp ý và hủy thì ngắt lượt như extension (chưa kiểm chứng riêng nhánh này).

### Đợt C: thay đổi lớn, cần quyết định của bạn

- [ ] **C-1 (C2)** Chế độ quyền: giữ `--dangerously-skip-permissions` (tự duyệt) hay hỏi qua `can_use_tool` như extension. Đây là lựa chọn sản phẩm, không phải lỗi kỹ thuật.
- [ ] **C-2 (C3)** Gửi `initialize` khi spawn để đồng bộ system prompt/hooks/agents như SDK.
- [ ] **C-3 (A3)** Stream theo token cho agy: giải mã `StreamCascadeReactiveUpdates` (`MessageDiff`) từ descriptor protobuf trong binary agy.
- [ ] **C-4 (C13)** `claude_bin()`: cho phép chỉ định binary của extension (`MUOP_CLAUDE_BIN`) để khớp phiên bản 2.1.341.
- [ ] **C-5** Build Linux và restart daemon theo AGENTS 5.3/7 sau khi sửa server.

---

## 4. Trạng thái cuối phiên

- **Đã làm và đã kiểm chứng live** (daemon đã restart với binary mới):
  - A-1: dừng lượt Claude (`/api/chat/stop`) trả `stopped: true`, tiến trình giữ nguyên PID, lượt sau trên cùng tiến trình trả lời đúng. Trạng thái lượt sau dừng là `interrupted` (suy ra từ transcript, không còn lỗi).
  - B-1: xếp hàng tin nhắn khi đang chạy, không lỗi, cùng PID, tin nhắn hiện trong lịch sử sau khi chỉ mục được dựng lại.
- **Đã kiểm chứng bằng test**: `cargo test` 418 pass, 3 ignored; `cargo fmt --check` sạch.
- **Chưa kiểm chứng live**: A-3 (agy trả lời nhiều câu hỏi) và A-4 (dừng agy, cần lượt agy thật, tốn quota).
- **Tạm thời đã gỡ**: drop-in `MUOP_CLAUDE_BIN` dùng để test (trỏ vào binary của extension). Máy này không có `claude` trong PATH nên chat Claude qua server không chạy được nếu không đặt biến này. Đây là tình trạng có sẵn trước khi sửa.
- **Dữ liệu test**: hai cuộc hội thoại Claude thử nghiệm nằm trong `/tmp/muop-stop-test` (haiku, sẽ xuất hiện trong danh sách session).
- **Phát hiện phụ**: `agy_cascade.rs` bị thay đổi trên đĩa trong lúc làm việc (khoảng 17 dòng trong khối test, không phải phần tôi sửa). Phần đó được giữ nguyên.

## 5. Ghi chú về phạm vi

- Không dùng `timeout` hay kill để ngắt tiến trình Claude/agy trong các thí nghiệm (quy tắc trong memory). Probe xếp hàng vẫn đang chờ tự kết thúc.
- Các thay đổi trong `server/` nằm trong cây làm việc đang có nhiều thay đổi chưa commit của nhánh `feature/extension-protocol`. Chưa commit.

## 6. Đợt tiếp theo (đã làm)

- **A-3 (agy, câu hỏi nhiều phần)** [VERIFIED live]: hai câu hỏi `ask_question`, trả lời theo định dạng `- <câu hỏi>: <đáp án>`, agent nhận đúng `A1: Xanh lá` và `A2: L`.
- **A-4 (agy, dừng)** [VERIFIED live]: dừng khi đang stream, trạng thái cuối `stopped`, không có lỗi, văn bản đã stream được giữ.
- **C-3 (agy, stream theo token)** [VERIFIED live]: `StreamAgentStateUpdates` của hub (`exa.jetski_cortex_pb`, giải mã từ descriptor trong binary). Khung là snapshot của bước đang đổi; delta = phần văn bản mới so với lần phát trước. Đo: văn bản tăng 37 → 343 → 377 ký tự theo từng lần lấy mẫu. Code: `agy_hub::stream_frames`, `chat/agy_cascade.rs::{spawn_text_stream, planner_texts_of_frame, emit_growth}`. Poll theo bước vẫn chạy để biết kết thúc lượt. `StreamCascadeReactiveUpdates` đã bị hub 2.39.0 từ chối (`reactive state is deprecated`).
- **C-1 (hỏi quyền dùng tool như extension)** [VERIFIED live qua REST]: bỏ `--dangerously-skip-permissions` ở chế độ thường. `can_use_tool` không phải AskUserQuestion được lưu thành `permissionRequest` trên luồng stream; `POST /api/chat/permission` trả lời allow (giữ `input` gốc, tool chạy, file được tạo) hoặc deny (tool không chạy, Claude báo bị từ chối). Hết 10 phút không trả lời thì từ chối. Trả lời lần hai báo lỗi đúng. App: `PermissionRequestCard` (Flutter), có widget test; chưa kiểm chứng bằng thao tác chuột thật.
- **Thay đổi hành vi cần biết**: tool cần quyền (Write, Bash không chỉ đọc, ...) giờ phải được duyệt trong app. Lệnh chỉ đọc như `echo` vẫn tự chạy (CLI tự phân loại).
- **Chưa làm**: thinking delta theo token cho agy (không thấy trong khung mẫu); lượt agy vẫn không khôi phục sau restart server (không có pid).

## 7. Tool dài, tác vụ nền và lượt tự sinh (điều tra 2026-12-11)

### 7.1 Kết luận

Lượt chat **không bị ngắt giữa chừng khi tool đang chạy**: lượt Claude và agy chờ kết quả tool trong cùng lượt nếu tool chạy xong trong khung chờ của chính CLI. Cái "ngưng" người dùng thấy xuất phát từ **tác vụ nền**:

1. Claude Code tự chuyển mọi lệnh foreground chạy quá **120 giây** sang nền (`Command did not complete within its 120s timeout and was moved to the background`). Agy tự chạy lệnh shell dài như tác vụ nền (`Tool is running as a background task`) và **bảo model kết thúc lượt** (`end the turn. DO NOTHING ELSE`).
2. Model kết thúc lượt, CLI phát `result`, muop đánh dấu lượt xong (`completed`).
3. Khi tác vụ nền xong, CLI/agy **tự sinh một lượt mới** (không có tin nhắn người dùng) để model đọc kết quả và trả lời. Muop **không theo dõi lượt này**: không có trạng thái đang chạy, không có stream, không có `finish_turn`. Câu trả lời cuối chỉ hiện về sau từ transcript.

### 7.2 Bằng chứng đã đo (live, không kill tiến trình)

| Tình huống | Kết quả |
|---|---|
| Claude CLI, lệnh `run_in_background` 20s | `result` ở 2.5s; ở 21.8s CLI phát `task_updated`, `task_notification`, rồi `init` + `assistant` + `result` (lượt tự sinh). |
| Claude CLI, lệnh foreground `python3 ... sleep(140)` mặc định | `tool_progress` mỗi 30s; ở **120s tự chuyển nền**; model kết thúc lượt ở 125s; lượt tự sinh ở 141.8s. |
| Claude CLI, cùng lệnh với `BASH_DEFAULT_TIMEOUT_MS=600000` | Chờ trong cùng lượt: `tool_result` ở 141.7s, một `result` duy nhất (`num_turns: 2`). |
| Muop + Claude, lệnh nền 25s | Stream `running=False` từ 3.3s; sidebar `completed` suốt thời gian chờ và suốt lượt tự sinh. |
| Muop + agy, lệnh 60-100s | Agy chạy lệnh nền, model kết thúc lượt ở ~11s; sidebar `completed`; lệnh xong thì agy tự tiếp tục (`SYSTEM_MESSAGE` rồi trả lời), muop không theo dõi. |
| Muop + Claude, gửi tin trong lúc lượt tự sinh đang chạy | **Race đã tái hiện**: `result` của lượt tự sinh kết thúc nhầm lượt của người dùng; mọi sự kiện trả lời `BETA` sau đó bị bỏ (`sự kiện ngoài lượt bị bỏ qua: assistant/result`). |

Tín hiệu có sẵn để nhận biết tác vụ nền:

- Claude (stream-json): `system/task_started`, `system/background_tasks_changed {tasks[]}`, `system/task_updated`, `system/task_notification {status}`, `tool_progress` (nhịp mỗi 30s).
- Agy: bước `GENERIC` trạng thái `RUNNING` có nội dung `Tool is running as a background task with task id: <cid>/task-N` (không tự đổi sang `DONE`); hoàn tất = bước `SYSTEM_MESSAGE` chứa `Task id "<cid>/task-N" finished with result`.

### 7.3 Nguyên nhân gốc trong code

- `chat/claude_session.rs::on_event`: khi `turn == None` thì log `sự kiện ngoài lượt bị bỏ qua` và `return` (cả `touch()` cũng không chạy).
- `chat/events.rs`: sự kiện `system` ngoài `init` và `thinking_tokens` bị bỏ.
- `chat/claude_session.rs::reap_loop`: đóng tiến trình sau `IDLE_TIMEOUT` = 10 phút không dùng, không xét tác vụ nền (và sự kiện ngoài lượt không làm mới `last_used`).
- `chat/claude_session.rs::start_turn`: `is_busy()` chỉ dựa vào `turn`; lượt tự sinh không đặt `turn` nên tin người dùng bị coi là lượt mới và ăn nhầm `result` của lượt tự sinh.
- `chat/agy_cascade.rs` (vòng theo dõi): kết thúc khi `IDLE` + không bước mới + đã thấy chạy; chỉ kiểm tra "bước còn đang chạy" cho subagent (`any_subagent_running`), không cho tác vụ nền của chính agent điều phối.
- `chat/agy_cascade.rs`: `TURN_LIMIT` 60 phút báo lỗi `Lượt agy quá thời gian` nhưng không hủy cascade (cascade vẫn chạy trên hub).
- Restart daemon: unit dùng `KillMode=process` nên tiến trình agent con sống tiếp, nhưng pipe stdout tới server cũ bị đứt; khi tác vụ nền xong CLI ghi ra pipe đứt nên lượt tự sinh sẽ mất.

### 7.4 Checklist (theo ưu tiên)

**P0: sửa ngay, rẻ, tác động lớn**

- [x] **L1 (Claude)** Đặt `BASH_DEFAULT_TIMEOUT_MS` và `BASH_MAX_TIMEOUT_MS` (mặc định 600000, cấu hình qua `app_settings`) khi spawn CLI trong `chat/claude_session.rs`/`chat/start.rs` và `claude/code/control.rs` nếu cần. Kiểm chứng: probe `python3 sleep(140)` cho đúng một `result`; test đơn vị kiểm tra env được truyền.
- [x] **L2 (Claude)** Đọc các sự kiện `system/task_*`, `background_tasks_changed`, `tool_progress` thay vì bỏ. Lưu danh sách tác vụ nền vào `ClaudeSession` (id, mô tả, thời điểm bắt đầu). Kiểm chứng: unit test parse bằng log thật từ `/tmp/claude-long/*.log` (đưa vào `server/tests/fixtures`).
- [x] **L3 (Claude)** Nhận lượt tự sinh: khi có `system/init` (hoặc `assistant`/`stream_event`) lúc `turn == None`, dựng `ActiveTurn` từ `TurnCtx` của lượt gần nhất (đánh dấu `autonomous`), bật stream `isRunning`, kết thúc bằng `result` qua `finish_turn`. Kiểm chứng: timeline muop cho thấy `running=True` trong lượt tự sinh và câu trả lời cuối hiện live.
- [x] **L4 (Claude)** Sửa race: lượt tự sinh đang chạy thì `is_busy()` phải `true` để tin người dùng đi đường xếp hàng (`queue_payload`); đếm payload đã ghi so với `result` đã nhận để gán đúng `result`. Kiểm chứng: `race_probe2.py` (đã tái hiện lỗi) phải cho `BETA` hiện đúng ở lượt của người dùng, không còn `bị bỏ qua`.
- [x] **L5 (Claude)** `reap_loop` không đóng tiến trình khi còn tác vụ nền; mọi sự kiện (kể cả ngoài lượt) làm mới `last_used`. Kiểm chứng: unit test với `IDLE_TIMEOUT` rút ngắn qua tham số.

**P1: hiển thị và cùng cơ chế cho agy**

- [x] **U1 (server + app)** Trạng thái mới "đang chờ tác vụ nền": thêm `backgroundTasks[]` vào `ChatTurnStreamState` và `SessionSummary`; `activeStepType = "background_wait"`. App: chip `Đang chờ tác vụ nền (N): <mô tả>`, spinner sidebar, nút "Dừng tác vụ"; widget test cho từng chuyển trạng thái (xem checklist UI trong AGENTS mục 00).
- [x] **G1 (agy)** Theo dõi tác vụ nền: nhận diện bước `GENERIC` `RUNNING` "background task" và `SYSTEM_MESSAGE ... finished`. Vòng theo dõi không kết thúc khi còn tác vụ chưa xong; nếu cascade `IDLE` mà còn tác vụ thì vào chế độ chờ (poll 2s như `SUBAGENT_POLL`) và mở lượt tự sinh khi cascade `RUNNING` lại. Kiểm chứng: `muop_timeline2.py` với agy, lệnh 60s.
- [x] **G2 (agy)** `TURN_LIMIT`: không tính thời gian chờ tác vụ nền; khi chạm giới hạn thì gọi `CancelCascadeInvocation` hoặc chỉ cảnh báo, không báo lỗi trong khi cascade còn chạy.
- [ ] **G3 (agy)** Race tin người dùng trong lượt tự sinh: kiểm chứng `SendUserCascadeMessage` khi cascade `RUNNING` (chưa đo).
- [ ] **G4 (agy)** Đường ACP dự phòng (ảnh, agent riêng, hub không chạy): kiểm tra hành vi tác vụ nền tương tự (chưa đo).

**P2: độ bền và quy trình**

- [ ] **R1** Restart daemon khi còn tác vụ nền: `/api/streams` báo `backgroundTasks`, `make restart-daemon` cảnh báo (hoặc từ chối) khi có; dài hạn tách I/O của agent con khỏi tiến trình server (FIFO hoặc socket) để lượt tự sinh không mất khi restart.
- [ ] **P1-prompt (Claude)** Thêm vào `--append-system-prompt`: lệnh dài thì đặt timeout lớn và chờ kết quả trong cùng lượt; không kết thúc lượt khi câu trả lời phụ thuộc kết quả tool (chỉ giảm tần suất, không thay cho L2-L4).
- [ ] **T1** Đưa các probe vào `server/scripts/` (`bg_probe`, `fg_probe`, `muop_timeline2`, `race_probe2`) thành bộ kiểm thử lặp lại được; chạy thật tốn quota nên mặc định dùng Haiku/`gemini-4-hydrogen-low`.

### 7.5 Quyết định cần bạn chọn

1. Trong lúc chờ tác vụ nền, **khung chat khóa hay mở**? Khuyến nghị: mở (xếp hàng tin nhắn như lượt đang chạy), chỉ hiện chip và nút dừng. Lý do: tác vụ nền có thể là dev server không bao giờ kết thúc, khóa composer sẽ kẹt vô hạn.
2. Mặc định chờ lệnh foreground tối đa 10 phút (L1): lệnh treo giữ lượt tới 10 phút (vẫn dừng được bằng nút Stop). Khuyến nghị: đồng ý.
3. Lượt tự sinh hiển thị như một lượt AI bình thường nối sau lượt trước (không có bong bóng người dùng). Khuyến nghị: đồng ý, đúng với extension.

### 7.6 Lỗi hồi quy tìm thấy khi kiểm tra (đã sửa)

Bảng `hidden_conversations`/`hidden_projects` đã tồn tại trong DB thật với schema cũ (2 cột) do người dùng đã xóa project/conversation trước đó. `CREATE TABLE IF NOT EXISTS` không thêm cột mới, nên bản có thùng rác trả thùng rác rỗng và báo `Không ghi được vào cơ sở dữ liệu` khi xóa. Đã thêm `migrate_schema` (`infra/store.rs`, thêm cột còn thiếu, chạy được nhiều lần) và test `migration_tests`. Đã kiểm chứng trên bản sao DB thật: thùng rác hiện đúng 2 project và 3 conversation đã xóa, xóa mới chạy được.

### 7.7 Quyết định đã chốt và trạng thái thực hiện (2026-12-11)

Quyết định của người dùng: (1) khung chat **khóa** như đang chạy trong lúc chờ tác vụ nền; (2) chờ lệnh foreground tối đa **10 phút**; (3) lượt tự sinh hiển thị **như lượt AI bình thường nối sau**.

| Mục | Trạng thái | Bằng chứng |
|---|---|---|
| L1 env Bash timeout | Xong, live | Muop + Claude, lệnh `python3 sleep(140)` foreground: `tool_use` 141s → `tool_result` → `done` ở 142s, một lượt, không `background_wait`. Cấu hình qua `app_settings.bash_timeout_ms` (10s đến 1 giờ). |
| L2 theo dõi tác vụ nền | Xong, live | `apply_background_event` (4 unit test dùng payload thật); stream `background_wait` kèm `backgroundTasks[]`. |
| L3 lượt tự sinh | Xong, live | Lệnh nền 25s: `background_wait` ở 2.6s (sidebar `running`), `init` của lượt tự sinh ở 26.6s, `done` ở 27.6s, câu trả lời `BG-DONE` có trong lịch sử. |
| L4 race | Xong, live | Tin gửi giữa lượt tự sinh được xếp hàng, stream chạy liên tục, câu trả lời `BETA` hiện đúng; log không còn `bị bỏ qua: assistant/result`. |
| L5 reap | Xong (đọc code, chưa test live) | `reap_loop` bỏ qua tiến trình còn tác vụ nền; mọi sự kiện làm mới `last_used`. Cần thử 10+ phút để kiểm chứng live. |
| Dừng khi chờ | Xong, live | `POST /api/chat/stop` gửi `stop_task`: stream `stopped` ngay, tiến trình `sleep 77` bị kết thúc, lượt sau (`OK2`) vẫn trả lời. |
| U1 app | Xong | `ChatTurnStreamState.backgroundTasks`; nhãn `Đang chờ tác vụ nền: <mô tả> (+N)`; `test/background_wait_test.dart` (4 ca). |
| G1 agy theo dõi tác vụ nền | Code xong, **chưa kiểm chứng live** | Tín hiệu qua hub: bước `RUN_COMMAND` chưa xong có `taskDetails` (`background_tasks_in`, 4 unit test). Cần daemon mới để thử với agy thật. |
| G2 agy `TURN_LIMIT` | Code xong | Không tính thời gian chờ tác vụ nền. |
| G3, G4, R1, prompt, T1 | Chưa làm | Xem 7.4. |

Phát hiện thêm khi kiểm chứng:

- CLI chặn lệnh `sleep N` đứng riêng (`Blocked: sleep ...`, yêu cầu dùng Monitor), nên probe cần dùng lệnh khác (python).
- Tác vụ bị dừng (`stop_task`) **không** đánh thức model; vì vậy trạng thái chờ có bộ hẹn giờ thoát (`WAIT_EXIT_GRACE` 4s) khi tác vụ nền hết mà không có lượt tự sinh.
- `tool_progress` do CLI phát mỗi 30s trong lúc lệnh foreground chạy (chưa dùng làm nhịp sống).

---

## 8. Codex: so sánh giao thức với extension OpenAI (`openai.chatgpt`, 2026-12-22)

Extension: `openai.chatgpt-26.1215.61830-linux-x64`. Nó đóng gói `codex` **0.179.0** (`bin/linux-x86_64/codex-package.json`), trùng với `codex-cli 0.179.0` trên PATH của máy này. Cả hai đều nói `codex app-server` (JSON-RPC qua stdin/stdout). Muop-agent tìm binary bằng `tools::require("codex")`, không hardcode đường dẫn.

Các method extension tham chiếu (đếm số file trong `out/` và `webview/`): `initialize`, `model/list`, `thread/start`, `thread/resume`, `turn/start`, `turn/steer`, `turn/interrupt`, `account/read`, `account/login/start`, `account/login/cancel`, `account/logout`, `account/rateLimits/read`, `account/login/completed`, `item/commandExecution/requestApproval`, `item/fileChange/requestApproval`, `item/permissions/requestApproval`, `item/tool/requestUserInput`, `turn/plan/updated`. Muop-agent dùng cùng tên method.

Mỗi dòng có trạng thái:
- **[VERIFIED]**: đã chạy thật trên server (script `server/scripts/test_codex_chat.py`, 25/25 PASS ngày 2026-12-22).
- **[CODE]**: suy ra từ đọc code, chưa chạy lại.
- **[TODO-LIVE]**: cần lượt thật hoặc thao tác khác để kiểm chứng (tốn quota, hoặc cần thao tác người dùng).

| # | Hạng mục | Extension (openai.chatgpt 26.1215) | muop-agent | Lệch | Trạng thái |
|---|---|---|---|---|---|
| X1 | Binary | `codex` 0.179.0 đóng gói trong extension | `codex` trên PATH (0.179.0), dò bằng `tools::require` (`codex/mod.rs`) | Không (cùng phiên bản) | [VERIFIED] so sánh phiên bản |
| X2 | Handshake `initialize` | `clientInfo {name: "Codex Extension", title: "Codex Extension"}`, `capabilities: {experimentalApi: true, extensions: {...}, mcpServerOpenaiFormElicitation: true, ...}` | `clientInfo {name: "muop-agent", title: "muop-agent"}`, `capabilities: {experimentalApi: true}` (`codex/mod.rs`) | Lệch: thiếu `extensions` và `mcpServerOpenaiFormElicitation` | [VERIFIED] handshake chạy (mọi lượt live đều qua đây); [TODO-LIVE] có cần hai capability còn lại cho yêu cầu form/elicitation không |
| X3 | `model/list` và id model | Liệt kê model, dùng mức từ `supportedReasoningEfforts` | Mỗi mức là một id `codex:<model>-<mức>`; model ẩn bỏ qua; cache 10 phút (`scanner/catalog.rs`) | Không | [VERIFIED] 53 id `codex:*` lấy từ server live |
| X4 | Thread mới / tiếp tục | `thread/start`, `thread/resume` | Lượt đầu `thread/start` (`ephemeral: false`), lượt sau `thread/resume` với `excludeTurns: true` (`chat/codex_session.rs::open_thread`) | Không | [VERIFIED] lượt mới và lượt nối tiếp nhớ ngữ cảnh (mã `CODEX-ALPHA-7319`) |
| X5 | `turn/start` với ảnh | Ảnh là item | Ảnh là item `localImage` với đường dẫn trên máy (`user_input`) | Không rõ phía extension | [TODO-LIVE] chưa gửi lượt có ảnh |
| X6 | Chèn tin khi đang chạy | `turn/steer` | `turn/steer` khi lượt đang chạy; `delivery: "steer"` (`chat/start.rs`) | Không | [VERIFIED] tin chèn được nhận, câu trả lời của lượt chứa marker chèn |
| X7 | Dừng lượt | `turn/interrupt` | `turn/interrupt`; tiến trình app-server dùng chung được giữ lại (`interrupt`) | Không | [VERIFIED] `stopped: true`, stream rời `activeStreams`, session `interrupted`, lượt sau trong cùng conversation trả lời đúng (`ALIVE-22`) |
| X8 | Quyền lệnh (chế độ hỏi) | `on-request`, `workspace-write` | Cùng chính sách; yêu cầu hiện trên stream dưới dạng `permissionRequest`, trả lời bằng `POST /api/chat/permission` (`answer_permission`) | Không | [VERIFIED] lệnh `touch` ghi ra ngoài vùng ghi: yêu cầu `Bash` hiện trên stream, allow thì lệnh chạy thật, lượt hoàn tất |
| X9 | Quyền: từ chối (deny) | Trả lời `decline` | `answer_approval(allow=false)` | Không | [TODO-LIVE] |
| X10 | Quyền: toàn quyền | `approvalPolicy: never`, `danger-full-access` | Cùng giá trị khi `codex_permission_mode = full` (`policy_params`) | Không | [TODO-LIVE] chưa đổi chế độ để kiểm chứng (chế độ mặc định là hỏi, khóa `codex_permission_mode` chưa có trong DB) |
| X11 | Câu hỏi `item/tool/requestUserInput` | Hiện câu hỏi cho người dùng | Bật `awaitingAnswer`; tin kế tiếp là đáp án (`try_answer`) | Không | [CODE] |
| X12 | Kế hoạch `turn/plan/updated` | Hiện checklist | Ghi thành bước (`checklist_text`) | Không | [CODE] |
| X13 | Đăng nhập: đọc trạng thái | `account/read` | `account/read` qua `codex_auth` (`GET /api/codex/auth/status`) | Không | [VERIFIED] trả `loggedIn: true`, email, gói `plus` |
| X14 | Đăng nhập: bắt đầu | `account/login/start` (`chatgpt`) | `account/login/start {type: "chatgpt"}`, trả `authUrl` (`codex_auth/mod.rs`) | Không | [CODE]; [TODO-LIVE] chưa chạy luồng đăng nhập (chưa đăng xuất, theo yêu cầu) |
| X15 | Đăng nhập: hoàn tất | Notification `account/login/completed` | Nhận notification, đẩy `codex:auth:update` và làm mới model `codex:*` | Không | [CODE]; [TODO-LIVE] |
| X16 | Đăng xuất | `account/logout` | `account/logout` xóa model và quota Codex đã lưu | Không | [CODE]; **không kiểm chứng** (theo yêu cầu không thử đăng xuất thật) |
| X17 | Quota | `account/rateLimits/read` | `GET /api/quota/codex`, notification `account/rateLimits/updated` đẩy `quotas:update` (`scanner/quotas.rs`) | Không | [CODE]; [TODO-LIVE] không gọi trong phiên này |
| X18 | Lịch sử từ rollout | Extension đọc lịch sử qua app-server | Đọc `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl` (`scanner/codex_rollout.rs`) | **Lỗi phát hiện**: xem X19 | [VERIFIED] bước trả lời và `provider: codex-cli` đúng; session `source: codex` |
| X19 | Bước tin người dùng (USER_INPUT) | Tin người dùng hiển thị khi mở lại | Parser chỉ đọc `event_msg.user_message` (`build_step`). Rollout Codex 0.179 không có `event_msg.user_message` mà ghi `event_msg.item_completed` với `item.type = "UserMessage"` | **LỖI phía server**: tin người dùng không thành bước, nên không hiện khi mở lại; tiêu đề session thành "Phiên Codex" | [VERIFIED] lượt live có 0 bước USER_INPUT; rollout có 8 dòng `response_item` role user nhưng 0 `user_message`. **Chưa sửa** (ngoài phạm vi, ghi nhận để xử lý riêng) |
| X20 | Khôi phục lượt sau khi server restart | Không rõ | Không có pid theo lượt, nên lượt Codex đang chạy không được nhận lại (`chat/codex_session.rs` đầu file) | Có chủ đích | [TODO-LIVE] |
| X21 | Chế độ quyền lưu ở đâu | Cài đặt của extension | Khóa `codex_permission_mode` (`ask` khi chưa đặt), tách với `claude_permission_mode` | Không | [VERIFIED] DB có `claude_permission_mode = full` nhưng không có `codex_permission_mode`, lượt Codex vẫn hỏi quyền |

### Kết quả kiểm chứng live (2026-12-22)

Lần chạy đầu (trước khi sửa script) báo 21 PASS nhưng **không đáng tin**: bước "nhớ mã" và bước steer cắt câu trả lời theo bước USER_INPUT, mà server không dựng bước này cho Codex (X19), nên lấy toàn bộ câu trả lời. Bước quyền không kích hoạt vì lệnh `touch /tmp/...` nằm trong vùng ghi của `workspace-write` (Codex cho phép ghi `/tmp`). Đã sửa script: cắt theo số bước trước khi gửi, và ghi tệp probe ra HOME (ngoài cwd và `/tmp`).

Lần chạy sau khi sửa: 25 PASS, 0 FAIL, 0 SKIP (`server/scripts/test_codex_chat.py`, model `codex:gpt-6.3-astra-low`, tài khoản plus).

### Việc còn lại
- X19: sửa `scanner/codex_rollout.rs` để dựng USER_INPUT từ `event_msg.item_completed` (`UserMessage`) và giữ `event_msg.user_message` cho bản cũ.
- X2: quyết định có gửi `extensions` và `mcpServerOpenaiFormElicitation` hay không.
- X9, X10, X11, X12, X14, X15, X17, X20: cần lượt hoặc thao tác riêng.
- Chưa kiểm chứng đăng xuất (X16) theo yêu cầu.
- `server/src/codex/mod.rs` đầu file còn ghi "Module này chưa được gọi từ phần chat", nhưng `chat/codex_session.rs` đã gọi. Cần cập nhật comment.
