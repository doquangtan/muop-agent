# Bộ test PM mode chạy trên server cô lập

Chạy server `muop-agent-server` ở cổng khác, với `HOME`/`TMPDIR` tạm và CLI `claude` **giả**. Không đụng server
gốc (cổng 8787/8788), không gọi model thật, không tốn quota, không dùng credential thật. Chỉ dùng Python 3 thư viện
chuẩn.

| File | Vai trò |
| :--- | :--- |
| `fake_claude.py` | CLI `claude` giả (stream-json hai chiều, tiến trình sống nhiều lượt, ghi transcript) |
| `harness.py` | Lớp `IsolatedServer`: dựng/dừng/kill/restart server cô lập, REST helper, helper kế hoạch PM |
| `scenarios.py` | 34 kịch bản live (a-z, aa-ah), mỗi ca một server cô lập riêng |
| `run_all.py` | Chạy các kịch bản, ghi kết quả, đối chiếu server gốc |
| `README.md` | Tài liệu này |

Các bộ kiểm thử cô lập khác dùng chung `harness.py`: `server/scripts/test_attachments_files.py` (đính kèm tệp), `server/scripts/test_conversation_sync.py` (đồng bộ room ChatView), `server/scripts/test_update_ota.py` (cập nhật OTA a–k, mục 8.30 `AGENTS.md`).

## Lệnh make (từ thư mục gốc repo)

```bash
make test-pm              # cargo test delegation:: (test Rust trong tiến trình)
make build-pm-test-server # cargo build debug vào server/target-pmtest (không đụng server/target/release, không restart daemon)
make test-pm-isolated     # build-pm-test-server rồi python3 -I server/scripts/pm_isolated/run_all.py
```

Chạy riêng: `python3 -I server/scripts/pm_isolated/run_all.py --list`, `--only a,slots,3` (chữ cái, tên hoặc số nhóm),
`--timeout N`. Trạng thái mỗi ca: `PASS`, `FAIL`, `KNOWN_GAP` (thiếu sót đã biết, chưa sửa), `KNOWN_BUG` (lỗi thật đã
tái hiện). Lần chạy 2026-12-25 (34 ca, tổng 166,2s): `PASS=28 FAIL=0 KNOWN_GAP=6 KNOWN_BUG=0` (`z` pm_ratelimit, `ac` coordinator_errors, `ad` quota_ceiling, `ae` quota_tool, `ag` tester_failure_loop và
`ah` plan_edit_pending là KNOWN_GAP vì mỗi ca có một phần chỉ kiểm được bằng unit test hoặc cần model thật; mọi kiểm tra còn lại của các ca đó PASS; `af` quota_ceiling_dispatch và `ab` coordinator_switch PASS); `cargo test` 972 passed (lần chạy 2026-12-23, chưa chạy lại ở lượt này). Ghi chú đầy đủ và giới hạn: mục 8.23 của `AGENTS.md`. Lưu ý: test Rust ghi vào DB thật của server (dọn dữ
liệu nhưng bộ đếm `seq` của `pm_events` nhảy), kịch bản live thì không.

## Chạy nhanh (smoke)

```bash
cd /home/john/Documents/muop-ecosystem/muop-agent   # thư mục gốc repo
python3 -I - <<'PY'
import sys; sys.path.insert(0, "server/scripts/pm_isolated")
from harness import IsolatedServer, guard_main_server
main = guard_main_server()                 # chụp PID/cổng/DB của server gốc (chỉ đọc)
with IsolatedServer() as srv:              # build (lần đầu) + start + chờ /api/ping
    srv.setup()
    res, session = srv.chat("[[FAKE ok]] xin chào")
    print([s.get("content") for s in session["steps"]][-1])
    srv.kill9()                            # SIGKILL đúng PID server (tiến trình con fake cũng bị kill)
    srv.start()                            # dùng lại DB cùng thư mục
print(main.check())                        # (True, {...}) nếu server gốc không đổi
PY
```

Lần đầu harness chạy `cargo build` (debug; `make build-pm-test-server` làm trước việc này) với `CARGO_TARGET_DIR=server/target-pmtest` (mất vài phút, **không
ghi đè** `server/target/release`). Muốn dùng binary có sẵn: `MUOP_TEST_SERVER_BIN=/đường/dẫn/muop-agent-server`.

## Biến môi trường

Harness (đọc):

| Biến | Ý nghĩa |
| :--- | :--- |
| `MUOP_TEST_SERVER_BIN` | binary server dùng thay vì tự build |
| `MUOP_TEST_KEEP_ROOT=1` | không xóa thư mục tạm khi dọn (để xem log) |

Server cô lập nhận (do harness đặt, xem `IsolatedServer.env()`): `HOME`, `TMPDIR`, `XDG_*` (đều trong thư mục
gốc tạm), `PORT` (cổng trống, khác 8787/8788), `MUOP_BIND_ADDR=127.0.0.1`, `MUOP_ISOLATED=1`,
`MUOP_ISOLATED_ROOT`, `MUOP_CLAUDE_BIN` (wrapper chạy `python3 -I fake_claude.py`), `SHELL=/bin/sh`,
`PATH` = thư mục `bin/` riêng (xem dưới), `MUOP_API_BASE`.

Núm thời gian PM (`server/src/delegation/knobs.rs`, chỉ có hiệu lực khi `MUOP_ISOLATED=1`), mặc định của
harness và cách ghi đè bằng `IsolatedServer(pm_env={...})`:

| Biến | Mặc định harness | Ý nghĩa |
| :--- | :--- | :--- |
| `MUOP_PM_WAKE_DEBOUNCE_MS` | 200 | gom sự kiện trước khi đánh thức model chính |
| `MUOP_PM_WAKE_RETRY_SECS` | 1 | thử lại đánh thức khi lỗi |
| `MUOP_PM_WAITER_GRACE_SECS` | 0 | khoảng sau `pm_next_event` coi là "model đang chờ" |
| `MUOP_PM_DECISION_TIMEOUT_SECS` | (không đặt) | hạn quyết định tính bằng giây thay cho phút của cài đặt |
| `MUOP_PM_IDLE_YIELD_POLLS` | (12) | số lần long-poll rỗng trước khi gợi ý `yield` |
| `MUOP_PM_EVENT_MAX_TIMEOUT_SECS` | (25) | trần `timeoutSecs` của `/api/delegation/events` |

Fake claude đọc: `FAKE_LOG` (nhật ký JSONL mọi lượt, mặc định harness: `<root>/logs/fake_claude.jsonl`),
`PM_INBOX` (`<root>/logs/pm_inbox.jsonl`), `PORT`/`MUOP_API_BASE` (để ack sự kiện), `FAKE_STATE_DIR`
(`<root>/home/.fake_claude`: cờ pm/noack theo session, sống qua `--resume`).

## Đánh dấu `[[FAKE ...]]` trong prompt

Có thể đặt nhiều đánh dấu một lượt, ví dụ `[[FAKE sleep=2]] [[FAKE files=a.txt,b/c.txt]] [[FAKE ok]]`.

| Đánh dấu | Hành vi |
| :--- | :--- |
| `[[FAKE ok]]` | trả lời kèm `<muop-report>` `status=done` |
| `[[FAKE blocked reason=...]]` | báo cáo `status=blocked`, `summary`/`issues` = reason (reason có thể chứa dấu cách) |
| `[[FAKE failed]]` | báo cáo `status=failed` (lượt vẫn thành công ở mức CLI) |
| `[[FAKE testfail issue=... recommend=...]]` | báo cáo tester thất bại: `<muop-report>` có `status=failed`, `issues`, `recommendations`, `checks` (nhiều mục ngăn bằng `\|`; nhận thêm `checks=...`, `summary=...`) |
| `[[FAKE testok]]` | báo cáo tester đạt: `<muop-report>` có `status=done` với `checks` (nhận thêm `checks=...`, `summary=...`) |
| `[[FAKE fail]]` | `result` có `is_error=true` (lượt lỗi ở mức CLI) |
| `[[FAKE crash code=N]]` | thoát đột ngột mã N giữa lượt (đã phát vài `stream_event`, không có `result`) |
| `[[FAKE ratelimit]]` | `rate_limit_event` rejected + `assistant` lỗi 429 + `result` lỗi "You've hit your limit" |
| `[[FAKE sleep=SECS]]` | giữ lượt SECS giây (SIGTERM kết thúc ngay, `interrupt` kết thúc lượt với lỗi) |
| `[[FAKE nomarker]]` | trả lời KHÔNG có khối `<muop-report>` (kể cả khi prompt worker đòi báo cáo) |
| `[[FAKE badreport]]` | khối `<muop-report>` JSON hỏng |
| `[[FAKE files=a,b]]` | ghi file thật vào cwd (đường dẫn tương đối; tuyệt đối hoặc `..` bị bỏ qua); `filesChanged` có các file đã ghi |
| `[[FAKE pm]]` | conversation PM. Nhận phong bì `<muop-pm-event ... toSeq="M">` → ghi 1 dòng JSON vào `$PM_INBOX` (`ts, conversationId, fromSeq, toSeq, kinds, acked`) rồi `GET /api/delegation/events?parentId=<sid>&afterSeq=M&timeoutSecs=1` để ack |
| `[[FAKE pm noack]]` | như trên nhưng KHÔNG ack (mô phỏng PM chết giữa chừng); cờ nhớ theo session cho tới khi có `[[FAKE pm]]` mới |
| `[[FAKE pm slowwake=SECS]]` | lượt đánh thức (phong bì) ack xong rồi GIỮ lượt SECS giây, `interrupt` kết thúc ngay (log `turn_end` `outcome=interrupted`, `envelope=true`): mô phỏng điều phối viên đang bận khi đổi điều phối viên. Cờ nhớ theo session |
| `[[FAKE pm editplan]]` | khi phong bì có `plan_revision_requested`: đọc `$FAKE_STATE_DIR/plan_edit.json`, POST `/api/delegation/plan/edit` (như `pm_edit_plan`), đổi tên file `.done`, ghi kết quả vào khóa `edit` của bản ghi `$PM_INBOX`, rồi ack. Cờ nhớ theo session |

Lượt chuyển giao điều phối viên (prompt có khối `<muop-pm-coordinator-takeover ...>`, nhóm 5): fake đọc
`parentConversationId` (dòng "Định danh BẮT BUỘC"), `planId`, `afterSeq`, danh sách task, gọi
`GET /api/delegation/events?parentId=<parent>&afterSeq=<mốc ack>` rồi lần nữa với `afterSeq=nextSeq` (ack sự kiện vừa
nhận, như model chạy vòng `pm_next_event`), và ghi vào `$PM_INBOX` một bản ghi có khóa `"takeover": true` (`parent`,
`planId`, `from`, `to`, `afterSeq`, `taskIds`, `unackedListed`, `kinds`, `seqs`, `model`). Các ca dùng `wake_envelopes`
(bản ghi không có `takeover`) và `takeovers` (bản ghi có `takeover`) để tách hai loại.

Không có đánh dấu: trả `FAKE-REPLY`; nếu prompt có chỉ dẫn `<muop-report>` (prompt worker) thì kèm báo cáo
`done`. Transcript được ghi TRƯỚC khi phát `assistant`/`result`, nên server bị kill giữa lượt thì transcript vẫn
đủ. Mọi lượt ghi vào `FAKE_LOG` (`start`, `turn`, `turn_end`, `crash`, `exit`...).

## Dựng kịch bản bằng harness

```python
srv = IsolatedServer(pm_env={"MUOP_PM_DECISION_TIMEOUT_SECS": "5"}).start()
pm = srv.bootstrap()                                   # setup + delegation + conversation PM (noack=False)
plan = srv.submit_plan([
    srv.task("T1", "ghi file [[FAKE files=t1.txt]] [[FAKE ok]]"),
    srv.task("T2", "[[FAKE blocked reason=thiếu dữ liệu]]"),
    srv.task("T3", "[[FAKE ok]]", depends_on=["T1", "T2"]),
])
srv.approve(plan["planId"])
srv.wait_for(lambda: "decision_required" in srv.event_kinds(), 60, what="decision_required")
srv.kill9(kill_children=False)                         # server chết, fake_claude (nếu còn) sống tiếp
srv.restart(hard=False)                                # cùng DB, cùng cổng
srv.cleanup()
```

Các hàm chính: `start/stop/kill9(kill_children)/restart(hard, kill_children)/cleanup`, `get/post/put`,
`setup`, `configure_delegation(**ghi_đè)`, `chat`, `create_pm_conversation(noack)`, `bootstrap`, `task`,
`submit_plan`, `approve`, `plan`, `events` (peek, không ack), `event_kinds`, `pm_inbox_records`,
`fake_log_records`, `wait_for(cond, timeout)`, `check_main_server()`.

### Vì sao server coi Claude là "đã đăng nhập"

Server hỏi `claude auth status --json` qua `MUOP_CLAUDE_BIN`. `fake_claude.py` trả
`{"loggedIn": true, "email": "fake@example.invalid", ...}` — không có `~/.claude/.credentials.json`, không sao
chép credential nào. Model dùng id dạng `claude-cli:fake-pm`, `claude-cli:fake-worker`; server không kiểm tra id
với danh sách model thật khi nhận lượt chat hay khi lưu cài đặt điều phối, và `claude --help` giả không có
`--effort` nên không có hậu tố mức. Ngoại lệ: `POST /api/delegation/coordinator/switch` CHỈ nhận model nằm trong danh sách
model (`scanner::default_models`); server cô lập không có model Claude thật nên các ca nhóm 5 ghi khóa
`claude_model_ids` vào `app_settings` của DB thử (`seed_models` trong `scenarios.py`).

### Seed quota giả (nhóm 5b, ca `ad` quota_ceiling, `ae` quota_tool và `af` quota_ceiling_dispatch)

Mức quota 5h CÒN LẠI tối thiểu (`coordinatorQuotaCeilingPct`; từ 2026-12-25 chặn khi còn lại < mức, trước đó là "đã dùng >= trần") và `delegate_quota` chỉ đọc quota đã lưu. `seed_claude_quota(srv, X)` ghi % ĐÃ DÙNG X (còn lại = 100 - X). `seed_claude_quota(srv, five_hour_used, weekly_used)` trong
`scenarios.py` DỪNG server, ghi JSON `{windows:[{key:"five_hour",window:"5h",utilization:<phần trăm đã dùng>,resetsAt,...}],...}`
vào `app_settings.claude_usage_state` của DB thử rồi chạy lại server (trạng thái limit của Claude chỉ nạp từ DB một lần,
nên phải restart; chế độ cô lập không có watcher quota nên số giả không bị ghi đè). `five_hour_used=None` = không có dữ liệu.
Cấu hình `coordinatorQuotaCeilingPct` đổi bằng `PUT /api/delegation/settings` (không cần restart). Điều phối viên là
`claude-cli:fake-pm`, nên mọi worker `claude-cli:*` dùng chung quota với nó; `codex:fake-codex` là model của CLI khác chỉ để
chứng minh không bị chặn/được gợi ý (không chạy worker codex). `ae` còn chạy `muop-agent-server mcp` qua stdio (helper `mcp_stdio`) và đọc
`prompt_full` trong FAKE_LOG để kiểm khối `<muop-pm-context version="7">` có nhắc `delegate_quota` và `quota_ceiling`. `af` seed quota 90% đã dùng (còn 10%) ĐẦU ca ở mức 0, duyệt kế hoạch T1 (`sleep=5`) → T2 → T3, rồi bật mức 20 bằng `PUT /api/delegation/settings` lúc T1 đang `running` để kiểm task kế hoạch bị chặn lúc khởi chạy (`failed` `quota_ceiling`, không tạo dòng `delegated_tasks`, không tự đổi model, `options` không có `resume`, `quotaHint`, `suggestedModels` loại `claude-cli:`, T3 `blocked`, `decision_required`), hạ mức về 0 rồi `replaces` đến `plan_closed` `pass`, kèm pha đối chứng mức 0 từ đầu.

### Vòng tester báo lỗi rồi test lại (ca `ag` tester_failure_loop)

Worker tester giả dùng `[[FAKE testfail issue=... recommend=...]]` (báo `status=failed` kèm `issues`, `recommendations`)
và `[[FAKE testok checks=...]]` (báo `status=done` kèm `checks`). Ca `ag` kiểm hai pha:
(1) kế hoạch `T-impl` (`coder`) → `T-test` (`tester`, `testfail`) → `T-doc` (`dependsOn: ["T-test"]`): kiểm `T-test`
`failed` `test_failed`, `task_failed` mang đúng `recommendations`/`fixHint` và `options` có `resume`, prompt worker tester
có quy tắc `KHÔNG sửa mã nguồn sản xuất` (còn coder không có), `T-doc` `blocked`, có `decision_required`; PM gọi
`pm_add_task` tạo `T-fix` (`coder`, `sleep=1.5`) rồi `T-retest` (`tester`, `dependsOn: ["T-fix"]`, `replaces: "T-test"`,
`testok`) → `T-test` `superseded`, `T-retest` chạy sau `T-fix`, `T-doc` chạy sau `T-retest`, đóng `plan_closed` `pass`;
(2) đối chứng `delegate_reply` gọi lại tester cũ với `[[FAKE testok ...]]` chạy lượt 2 (`retriesUsed=1`) tới `task_completed`
và `plan_closed` `pass`. KNOWN_GAP: agy/Codex thật, hành vi model tester/PM thật và hiển thị Flutter không nằm trong ca này.

### Sửa kế hoạch chờ duyệt (nhóm 5c, ca `ah` plan_edit_pending)

Điều phối viên giả bật bằng `[[FAKE pm editplan]]` (`ctx.server(pm_flag="editplan")`). Khi phong bì đánh thức có sự kiện
`plan_revision_requested`, `fake_claude.py` đọc body JSON từ `$FAKE_STATE_DIR/plan_edit.json` (kịch bản ghi trước; điền `planId`
của sự kiện nếu thiếu), POST `/api/delegation/plan/edit` (tương đương tool MCP `pm_edit_plan`), đổi tên file thành `.done`
(dùng một lần), ghi kết quả vào khóa `edit` của bản ghi `$PM_INBOX`, rồi ack. Ca `ah` kiểm: nộp plan 3 task giữ `pending_approval`;
`task-note` và `request-revision` (kể cả 400 khi không có ghi chú); điều phối viên giả được đánh thức và sửa (sửa T2, thêm T3, xóa T4,
đổi mục tiêu, reply); plan vẫn `pending_approval`, `revision` 1, ghi chú `addressed` kèm `coordinatorReply`, không plan mới, không
worker nào chạy trước khi duyệt; nhánh lỗi (vòng `dependsOn`, edit rỗng, task không có, xóa task còn bị phụ thuộc, thêm task
thiếu prompt, model bị chặn bởi mức quota còn lại tối thiểu ở cả sửa và thêm task, edit và task-note sau khi duyệt) đều bị từ chối
và GET plan trước/sau giống hệt, không thêm sự kiện; duyệt xong chạy T1-T3 đến `plan_closed` verdict `pass`. KNOWN_GAP: model thật
gọi `pm_edit_plan`, tool MCP qua stdio với lượt chat thật và giao diện Flutter không nằm trong ca này.

## Các bảo vệ an toàn

- Server thử bị từ chối khởi động nếu `MUOP_ISOLATED=1` mà `PORT` là 8787/8788, bind khác `127.0.0.1`, hoặc
  `HOME`/`TMPDIR` không nằm trong `MUOP_ISOLATED_ROOT` (`server/src/infra/isolation.rs`). Ở chế độ này server
  bỏ qua mọi bước khởi động có tác động ngoài dữ liệu chat (tray, bridge, MCP, quay màn hình, web...).
- Thư mục gốc tạm tạo bằng `tempfile.mkdtemp` (`/tmp/muop-pmtest-*`, ngoài repo nên không cần `.gitignore`).
  `HOME`, `TMPDIR`, `XDG_*`, project, log đều nằm trong đó. Không truyền `DISPLAY`/`DBUS`.
- `PATH` của server là thư mục `bin/` riêng chỉ có symlink công cụ hệ thống tối thiểu (`SAFE_TOOLS`); KHÔNG có
  `agy`, `codex`, `claude`, `systemd-run`, `ssh`, `curl`, `docker`. Server vẫn tự thêm `/usr/local/bin`, `~/.local/bin`
  (trong HOME tạm)... vào đường dò, nên hãy chắc `/usr/local/bin` không có `agy`/`codex`.
- Server chạy trong nhóm tiến trình riêng (`start_new_session`). Harness **không bao giờ** `pkill`/`killall` theo tên:
  chỉ kill PID do chính nó spawn và các PID mà `/proc/<pid>/environ` chứa đúng
  `MUOP_ISOLATED_ROOT=<thư mục gốc tạm của lần chạy này>` hoặc cwd nằm trong thư mục đó (tiến trình `fake_claude`
  do server spawn). `cleanup()` kiểm tra không còn tiến trình nào như vậy rồi mới xóa thư mục; còn sót thì giữ
  thư mục và in cảnh báo.
- `guard_main_server()` chụp PID đang LISTEN cổng 8787, mã `GET /api/ping`, và số dòng từng bảng DB gốc (mở
  `mode=ro`, `PRAGMA query_only`). `.check()` báo lỗi nếu PID đổi hoặc server gốc không còn trả 200; thay đổi số
  dòng DB chỉ là ghi chú (server gốc có thể đang được dùng).
- `atexit` và handler SIGINT/SIGTERM của harness đều gọi `cleanup()`.
- Lỗi build/chạy không được "sửa" bằng `make restart-daemon`/`make build-*`: các lệnh đó đụng server gốc.

## Debug khi treo

1. `MUOP_TEST_KEEP_ROOT=1` giữ lại thư mục tạm. Xem `<root>/logs/server.log` (server, mỗi lần start có dòng
   `===== start #N`), `fake_claude.jsonl` (mọi lượt/exit của fake), `pm_inbox.jsonl` (phong bì PM đã nhận).
2. Server không lên: `wait_ready` in 40 dòng cuối của `server.log`; thường do `isolation::validate` (cổng,
   `MUOP_BIND_ADDR`, `HOME`/`TMPDIR`) hoặc cổng bị chiếm.
3. Lượt chat không xong: xem `GET /api/streams` và `fake_claude.jsonl` (có `turn_end` chưa? `crash`? `exit`?). Fake
   dùng `[[FAKE sleep=N]]` sẽ giữ lượt đúng N giây.
4. PM không đánh thức: kiểm `srv.events()` (peek) và `pm_inbox`; nhớ `MUOP_PM_WAITER_GRACE_SECS` và rằng
   `wait_for` chỉ đọc (peek) nên không làm sai lệch mốc ack.
5. Tiến trình sót: `python3 -I -c "import sys; sys.path.insert(0,'server/scripts/pm_isolated'); import harness; print(harness.procs_of_root('<root>'))"`.
   Chỉ kill chính các PID đó (`kill <pid>`), đừng dùng `pkill`.
