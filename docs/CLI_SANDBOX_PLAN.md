# Kế hoạch: sandbox bwrap theo tài khoản cho Claude Code và Codex (giống agy sandbox)

> Mục tiêu: người dùng thêm nhiều tài khoản **Claude** và **Codex** chạy trong `bwrap` với HOME riêng (như `Agy · <tên>`), với **đủ tính năng và thao tác UI y chang tài khoản chính**; chỉ khác nhãn `Claude · <tên sandbox>` / `Codex · <tên sandbox>`.
> Tài liệu mẫu đã làm cho agy: `docs/handoff/8.31-agy-sandbox-bwrap.md`. Tài liệu này là hợp đồng cho các worker; kết quả cuối ghi vào `docs/handoff/8.32-cli-sandbox-claude-codex.md`.

## 1. Quyết định thiết kế (người dùng có thể đổi trước khi duyệt)

| # | Quyết định | Lý do |
| :--- | :--- | :--- |
| D1 | Module mới `server/src/cli_sandbox/` dùng chung cho Claude và Codex, **tái dùng** `agy_sandbox::bwrap` (`build_argv`, `BindSpec`, `build_env`, `wrap_command_with_spec`). Mã agy giữ nguyên hành vi. | Một nơi dựng argv, một bộ test cô lập; không nhân đôi 1700 dòng bwrap. |
| D2 | Profile: `<app_data>/claude-sandboxes/<id>/home` và `<app_data>/codex-sandboxes/<id>/home`; HOME riêng bind **cùng đường dẫn** HOME thật (đường dẫn project/transcript không đổi). `id` = `sb-` + 12 hex. | Giống agy (mục 8.1 của 8.31). |
| D3 | DB: bảng `cli_sandbox_account(provider, id, label, created_at, share_git, share_ssh)` và `conversation_cli_account(conversation_id, provider, account_id)`; thêm bằng migration idempotent. Không đụng bảng agy. | Tách provider bằng cột, không thêm 2 cặp bảng. |
| D4 | Id model có hậu tố tài khoản: `claude-cli:<model>[-<effort>]@<id>`, `codex:<model>-<mức>@<id>`. Dùng và tổng quát hoá `chat::provider::{split_account, qualify_account, normalize_account_model}` (hiện chỉ cho agy). | Điều phối PM, quota, bàn giao cùng cơ chế đã chạy với `agy:<model>@<id>`. |
| D5 | Route cũ nhận thêm `accountId` tùy chọn (auth, quota, extensions, context, permission) thay vì route song song; thêm CRUD `/api/claude/sandbox/accounts`, `/api/codex/sandbox/accounts`, `GET/PUT /api/conversation/cli-account`. Event auth thêm trường `accountId`. | UI dùng lại đúng widget; thiếu `accountId` = tài khoản chính (tương thích ngược). |
| D6 | Chế độ quyền (`claude_permission_mode`, `codex_permission_mode`) **dùng chung theo provider**, tài khoản sandbox kế thừa; chip quyền, thẻ duyệt, thẻ plan, câu hỏi AI không đổi. | "UI y chang". Chế độ riêng theo tài khoản chỉ làm khi người dùng yêu cầu. |
| D7 | Codex: một `codex app-server` **mỗi tài khoản** (map `AccountKey` → client); tài khoản chính vẫn dùng `shared()`. Claude: tiến trình sống mỗi conversation (đã có) được bọc bwrap. | Token và `CODEX_HOME` nằm trong HOME riêng của từng tài khoản. |
| D8 | Chỉ Linux có `bwrap` (`supported:false` nơi khác). Không D-Bus/keyring trong sandbox; token ở file trong HOME riêng (Claude: `~/.claude/.credentials.json`; Codex: `$CODEX_HOME/auth.json`), cần xác nhận ở spike. | Giống agy nhưng không cần keyring riêng nếu hai CLI đều ghi file. |
| D9 | **Đăng nhập OAuth cần người dùng thao tác thật.** Các task live-test cần tài khoản đã đăng nhập nằm ở giai đoạn cuối và có điểm dừng chờ người dùng. | Không tự đăng nhập hộ. |

## 2. Rủi ro phải kiểm chứng ngay ở giai đoạn spike

1. **Codex có sandbox riêng** (`workspace-write` dùng bwrap/landlock) → lồng trong bwrap bị AppArmor `unpriv_bwrap` chặn (mục 2.4 của 8.31). Cách xử lý dự kiến: chạy Codex trong sandbox ngoài với `sandbox: danger-full-access` và giữ nguyên `approvalPolicy` (chế độ hỏi vẫn hỏi, chỉ tắt lớp sandbox lồng). Cần đo xem hành vi hỏi quyền có đổi không.
2. **Binary `claude`** là symlink `~/.local/bin/claude -> ~/.local/share/claude/versions/<v>`; `path_ro_binds` đã xử lý symlink PATH, nhưng cần đo `claude auth login`, `claude auth status --json`, kênh control (`initialize`, `get_usage`) trong HOME trống.
3. **Claude ghi `~/.claude.json`** (onboarding, MCP user scope, `oauthAccount`) và `~/.claude/` (projects, plans, todos, statsig, shell-snapshots). Cần biết file nào bắt buộc để không hiện màn hình onboarding.
4. **Điểm tới OAuth**: `claude auth login` trong sandbox mở trình duyệt thế nào (không có xdg-open) — hiện server dùng PTY lấy link (`claude_auth/login.rs`); Codex `account/login/start {type: chatgpt}` mở cổng callback localhost (mạng dùng chung nên ổn, cần đo).
5. **Nhận lại lượt sau restart** (`chat/recovery.rs::conversation_from_argv`, `select_victims`): Claude trong bwrap có argv khác; phải nhận diện như đã làm cho agy.

## 3. Ma trận tính năng cần tương đương (rà từ mã Claude chính)

Cột "Điểm chạm" là nơi mã hiện đang giả định một HOME/tiến trình duy nhất. Mỗi dòng phải có lời giải ở tài khoản sandbox, và test.

### 3.1. Claude (`claude-cli:*`)

| # | Tính năng | Điểm chạm hiện tại | Cách làm cho sandbox |
| :--- | :--- | :--- | :--- |
| C-1 | Chạy lượt chat (tiến trình sống mỗi conversation, stream-json, `--resume`) | `chat/claude_session.rs` (spawn), `chat/start.rs` (`claude_bin`, `claude_args`) | Bọc `wrap_command_with_spec`; `ClaudeSession.spec` thêm tài khoản để đổi tài khoản thì spawn lại; cwd = project bind rw |
| C-2 | Kênh điều khiển: `initialize` (model, account), `get_usage`, `get_context_usage` | `claude/code/control.rs` (`query`, `query_session`) | Tham số `AccountKey`, bọc bwrap, không ghi transcript |
| C-3 | Danh sách model + mức effort (`--help`) | `claude/code/cli.rs` (`effort_levels` cache toàn cục), `scanner/catalog.rs` | Model theo tài khoản (đăng nhập khác gói khác model); effort có thể dùng chung cache nhưng phải gọi được trong sandbox |
| C-4 | Đăng nhập/đăng xuất/trạng thái (`claude auth status --json`, PTY login, dán mã) | `claude_auth/{mod,login,rpc,socket}.rs`, `api/claude_auth.rs` (state toàn cục `CURRENT`, cache TTL) | State theo `AccountKey`; chạy lệnh trong bwrap; event `claude:auth:update` có `accountId`; hủy/dán mã theo tài khoản |
| C-5 | Quota 5h/tuần, rate-limit event, backoff, `claude_usage_state` | `claude/code/limits.rs` (`limits_state` toàn cục, khóa DB `claude_usage_state`), `scanner/quotas.rs`, `scanner/quota_refresh.rs`, `api/quota.rs` | Trạng thái và khóa DB theo tài khoản (`claude_usage_state@<id>`), `GET /api/quota/claude?accountId=`, watcher có nhịp riêng cho từng tài khoản đã đăng nhập |
| C-6 | Lịch sử/transcript, danh sách conversation, chi tiết, phân trang, chỉ mục SQLite | `claude/code/{paths,sessions,session_files,transcript,transcript_index,steps,cache,status}.rs`, `scanner/{list,summary,detail}.rs` (`projects_dir()` = `~/.claude/projects`) | Đa gốc: Main + `<profile>/home/.claude/projects`; chỉ mục tách theo gốc (như `AgyRoot`); `SessionSummary` có `accountId` chung |
| C-7 | Theo dõi thay đổi (watcher `notify`) | `scanner/watch.rs`, `claude/code/watch.rs` | Đăng ký/gỡ gốc sandbox động khi thêm/xóa tài khoản |
| C-8 | Sơ đồ subagent, lane, Agent map | `claude/code/lanes.rs`, `scanner/subagents.rs`, `delegation/lanes.rs` | Đọc `subagents/` theo gốc của tài khoản |
| C-9 | Quyền công cụ (`can_use_tool`, ask/full), thẻ duyệt, `POST /api/chat/permission` | `chat/claude_channel.rs`, `chat/args.rs`, `api/chat.rs`, `api/permissions.rs` | Không đổi giao thức; định tuyến theo conversation (đã khóa theo `cid`); D6 |
| C-10 | Plan mode (`/plan`, `ExitPlanMode`, thẻ plan, file `~/.claude/plans`) | `claude/questions.rs` (đọc `home_dir()/.claude/plans`), `api/plans.rs`, `chat/claude_session.rs::reopen_after_plan` | Đọc file plan trong HOME riêng của tài khoản của conversation |
| C-11 | Câu hỏi AI (`AskUserQuestion`), `claude/pending`, `claude/respond` | `claude/questions.rs`, `api/claude.rs` | Không đổi; kiểm bằng test |
| C-12 | Steer/follow-up khi lượt đang chạy, Stop/interrupt, tác vụ nền, `ScheduleWakeup` | `chat/claude_session.rs`, `chat/queue.rs` | Qua stdin của tiến trình trong bwrap; Stop dùng `killpg` nhóm bwrap; không dùng `--die-with-parent` cho tiến trình sống nhiều lượt nếu cần sống qua restart (đối chiếu hành vi hiện tại `KillMode=process`) |
| C-13 | Nhận lại lượt sau restart server | `chat/recovery.rs` (`conversation_from_argv`, `scan_live_turns`), `chat/claude_session.rs::adopt` | Nhận diện argv trong bwrap, marker env `MUOP_CLI_HOST`, giữ mọi hậu duệ khi dọn |
| C-14 | Ảnh/tệp đính kèm | `chat/attachments.rs` (stream-json ảnh), thư mục `uploads` | `uploads_dir` ro-bind (đã có trong `BindSpec`) |
| C-15 | MCP `muop-agent` (verify_*, delegate_*, desk_*) | `mcp/install.rs::ensure_claude_registration` (`claude mcp add -s user` ghi `~/.claude.json` của HOME hiện tại) | Gieo `~/.claude.json` của profile (mục `mcpServers.muop-agent`, `env.PORT`); bind ro binary server; không sao chép credential |
| C-16 | Cấu hình người dùng: `CLAUDE.md`, `settings.json`, skills, agents, commands, plugins | `claude/code/extensions.rs` (`~/.claude`), `api/claude.rs` (`/api/claude/extensions`) | Kế thừa một lần từ tài khoản chính theo cờ `InheritFromMain` (mặc định: `CLAUDE.md`, MCP; tắt: settings, skills); `GET /api/claude/extensions?accountId=` |
| C-17 | Cửa sổ ngữ cảnh (`/api/session/context`), `/compact`, `/context` | `context_usage/{mod,sources,estimate}.rs` (đọc memory `~/.claude`), `chat/context_window.rs` | Tham số tài khoản; đọc memory/CLAUDE.md trong HOME riêng |
| C-18 | File thay đổi, `filesTouched`, side effects | `claude/code/{file_changes,side_effects}.rs` (git) | Không đổi (project bind rw); kiểm bằng test |
| C-19 | Tự gửi lại khi rate limit, hẹn giờ, quota stall | `chat/{retry,schedule,quota_stall}.rs` | Quota/giới hạn theo tài khoản; thẻ quyết định giữ nguyên |
| C-20 | Bàn giao khi đổi provider/tài khoản, chuỗi `thread` | `chat/handoff.rs` (`provider_key`), `chat/thread.rs` | `provider_key` = `claude-cli@<id>` / `codex@<id>`; `/api/chat/handoff` nhận `accountId` |
| C-21 | Điều phối PM (model + quota + điều phối viên + worker) | `delegation/{quota_guard,coordinator,mod,lanes}.rs`, `chat/provider.rs` | `claude-cli:<m>@<id>`; quota độc lập theo tài khoản; `delegate_quota` có dòng riêng; đổi điều phối viên sang model sandbox |
| C-22 | Thùng rác, xóa mềm/cứng | `trash/mod.rs`, `api/trash.rs`, `api/deletion.rs` | Purge ở mọi gốc claude/codex của sandbox + gỡ liên kết tài khoản |
| C-23 | Bot Telegram/Zalo (chọn model, quota dưới `@model`, duyệt quyền) | `telegram/*`, `zalobot/*`, `bot_http.rs` | Liệt kê model tài khoản sandbox, quota theo tài khoản; ngoài phạm vi nếu bot chỉ dùng Main (ghi rõ trong báo cáo) |
| C-24 | Bridge máy chính/phụ (`peer:`) | `bridge/*`, `fsmount/*` | Ngoài phạm vi (ghi giới hạn) |
| C-25 | Xóa tài khoản: dừng tiến trình, xóa profile + liên kết, 409 khi còn lượt chạy | (mới) `api/cli_sandbox.rs` | Giống `delete_account_with` của agy |
| C-26 | Chia sẻ git/ssh tùy chọn | `agy_sandbox/bwrap.rs::apply_sharing` | Cùng cột `share_git`, `share_ssh` |

### 3.2. Codex (`codex:*`)

| # | Tính năng | Điểm chạm hiện tại | Cách làm cho sandbox |
| :--- | :--- | :--- | :--- |
| X-1 | `codex app-server` (JSON-RPC, handshake, tái tạo khi chết) | `codex/{mod,process,rpc}.rs` (`shared()` một tiến trình) | Registry client theo `AccountKey`, spawn qua bwrap, `process_group(0)` + `killpg` |
| X-2 | Đăng nhập ChatGPT, trạng thái, hủy, đăng xuất, event `codex:auth:update` | `codex_auth/{mod,socket}.rs` (state toàn cục), `api/codex.rs` | State theo tài khoản; notification `account/login/completed` gắn đúng tài khoản |
| X-3 | Lượt chat (thread start/resume, turn/start, steer, interrupt) | `chat/codex_session.rs` (client `shared()`) | Chọn client theo tài khoản của conversation; không rơi về Main khi thiếu |
| X-4 | Quyền (`ask`/`full` → approvalPolicy + sandbox), duyệt trên stream, câu hỏi `requestUserInput`, kế hoạch | `chat/codex_session.rs`, `api/permissions.rs` | D6; lồng sandbox: rủi ro #1 |
| X-5 | Model + mức suy luận (`model/list`), cache 10 phút | `scanner/catalog.rs::parse_codex_models` | Cache theo tài khoản |
| X-6 | Quota (`account/rateLimits/read`, notification đẩy `quotas:update`) | `scanner/quotas.rs`, `codex_auth::publish_quotas` | Theo tài khoản |
| X-7 | Lịch sử rollout `$CODEX_HOME/sessions/**`, chỉ mục tăng dần | `scanner/codex_rollout.rs` (`codex_home()`), `scanner/watch.rs`, `context_usage/codex.rs` | Đa gốc theo `<profile>/home/.codex`; chỉ mục tách gốc |
| X-8 | Đồng bộ conversation (`CODEX_HOME`) | `conversation_sync.rs` | Theo gốc tài khoản |
| X-9 | Điều phối PM, bàn giao, thùng rác, xóa tài khoản, git/ssh | như C-20..C-26 | như C-20..C-26 |

## 4. Giao diện (y chang tài khoản chính, chỉ đổi nhãn)

- Màn **Tài khoản**: dưới thẻ Claude và thẻ Codex thêm khối "Tài khoản sandbox" (thêm, đổi tên, đăng nhập, đăng xuất, xóa, cờ git/ssh) giống `AgySandboxSection`; **tách widget dùng chung** theo provider thay vì sao chép 1900 dòng.
- Menu chọn CLI trong chat: nhóm `Claude · <tên>` và `Codex · <tên>` ngay sau `Claude`/`Codex` (id nhóm có tiền tố `<accountId>|`), mức suy nghĩ/suy luận, quota từng tài khoản, thanh quota đầu chat đúng tài khoản, làm mới khi mở thẻ và khi lượt kết thúc.
- Chat có sẵn đổi sang tài khoản sandbox đi qua bàn giao liên tục (mục 8.19); **không** thêm picker trong composer (đã bỏ ở agy).
- Chip quyền, thẻ duyệt, thẻ plan, hàng đợi, hẹn giờ, Stop, ảnh, `/plan`, `/compact`, cửa sổ ngữ cảnh, Agent map, thùng rác: không đổi widget.
- Điều phối PM: picker model/thẻ rule/sheet đổi điều phối viên hiện `<tên model> · <nhãn tài khoản>` cho cả ba provider.
- Wizard Khởi tạo: không đổi (tài khoản sandbox thêm sau ở màn Tài khoản).
- Mọi thao tác theo `AGENTS.md` mục 00 (phản hồi ngay, đối soát GET, không kẹt trạng thái bận, test widget).

## 5. Thứ tự và phụ thuộc (chi tiết ở kế hoạch `delegate_submit_plan`)

1. **Spike** (không đổi mã): S1 Claude trong bwrap, S2 Codex trong bwrap (gồm sandbox lồng).
2. **Nền**: N1 `cli_sandbox` + DB + bwrap tổng quát; N2 tổng quát hoá id model/tài khoản (`chat/provider.rs`); N3 gốc quét đa tài khoản chung (scanner).
3. **Claude server**: bọc tiến trình, auth, quota/model, lịch sử, MCP/seed/extensions/plan, nhận lại lượt.
4. **Codex server**: registry client, auth, lượt chat, rollout, quota/model.
5. **Dùng chung**: REST CRUD, thùng rác, điều phối PM, bàn giao, bot.
6. **Flutter**: repository/entities chung, màn Tài khoản, menu model + quota, điều phối, test widget.
7. **Tài liệu + script tương đương** (`server/scripts/test_cli_sandbox_parity.py`), rồi **kiểm thử live** sau khi người dùng đăng nhập tài khoản sandbox (D9).

## 6. Quy tắc cho mọi worker

- Đọc `AGENTS.md` mục 8.0 và `docs/handoff/8.31-agy-sandbox-bwrap.md` trước khi sửa.
- Không hardcode đường dẫn/tên user; công cụ dò bằng `infra::tools`. Mọi lệnh trong sandbox đi qua `wrap_command`/`wrap_command_with_spec`.
- Không ngắt agy/claude/codex bằng timeout/kill (chỉ nút Dừng). Không restart daemon (PM làm ở bước cuối).
- Hai task cùng wave không sửa chung file; chỉ sửa trong `scopeFiles`. `cargo check` có thể báo lỗi do file của task khác đang sửa: chỉ xử lý lỗi thuộc phạm vi của mình, ghi rõ phần còn lại.
- Kết thúc: `cargo fmt --check`, `cargo check`, test của module mình (`cargo test <module>` với `--test-threads=1` cho `delegation::`), `flutter analyze` sạch nếu sửa `lib/`. Báo "đã kiểm chứng" và "chưa kiểm chứng" rõ ràng.

### 6.1. Điều chỉnh sau spike S1/S2 (ƯU TIÊN hơn mô tả cũ ở các mục trên và trong prompt task)

Nguồn: `docs/test-reports/cli-sandbox/S1-claude.md`, `S2-codex.md`. Mọi worker liên quan phải đọc mục KHUYẾN NGHỊ của báo cáo tương ứng.

**Binary và bind (N1, CL1, XC1):**
- Binary `claude` và `codex` thường là symlink bị HOME riêng che đích (`~/.codex/packages/standalone/current/...`; `claude` nằm dưới `~/.nvm/...` hoặc `~/.local/share/claude/versions/<v>`). Phải `canonicalize` rồi `--ro-bind` **đích thật** và thư mục chứa nó; không chỉ dựa vào PATH của tiến trình server (`infra::tools::search_path()`).
- Không dùng `app_data_dir()` làm `cwd` của truy vấn control trong sandbox (bị HOME riêng che): dùng thư mục rỗng trong profile.

**Dọn tiến trình (D7, XC1, CL1):** `killpg(SIGTERM)` đơn lẻ để sót `inner bwrap` (PID 1 của namespace bỏ qua SIGTERM) và cháu `setsid`. Hai cách đã kiểm chứng sạch: `killpg(SIGKILL)` hoặc `--die-with-parent`. Quy tắc: tiến trình Codex app-server của tài khoản sandbox DÙNG `--die-with-parent` (app-server dùng chung của Main vốn cũng chết khi restart daemon, nên không mất tính năng) và `shutdown_account` leo thang SIGTERM → SIGKILL. Claude sống nhiều lượt: giữ hành vi hiện tại (sống qua restart, `KillMode=process`) nên KHÔNG `--die-with-parent`; dừng bằng nút Dừng/`killpg` như tiến trình Claude chính, kèm leo thang SIGKILL khi xóa tài khoản.

**Claude (CL1, CL2, CL4):**
- `claude auth status --json` thoát mã 1 khi chưa đăng nhập nhưng vẫn in JSON hợp lệ: luôn parse stdout bất kể exit code.
- Kênh control `initialize/get_usage/get_context_usage` trả `success` ngay cả khi chưa đăng nhập (`tokenSource: none`, `rate_limits: null`): coi đó là "chưa đăng nhập", không phải lỗi.
- `claude auth login` qua PTY in được URL (OSC 8 và text thuần) mà không cần `DISPLAY`/`xdg-open`/D-Bus; khớp `find_login_url`.
- Gieo `~/.claude.json` của profile: `hasCompletedOnboarding=true`, `theme="dark"`, `autoUpdates=false`, `mcpServers.muop-agent` (kèm `env.PORT`). KHÔNG sao chép `.credentials.json`, `oauthAccount`, và KHÔNG sao chép `settings.json` mặc định (có thể kéo theo `sandbox.enabled=true` làm Claude tự dựng bwrap lồng và lỗi).
- `chat/recovery.rs::conversation_from_argv` hiện loại phiên Claude sống (`--input-format stream-json`, không `-p`): phải nhận được phiên đó khi nằm sau `--` của bwrap.
- Token Claude trên Linux: backend plaintext `~/.claude/.credentials.json` trong HOME riêng (chưa kiểm chứng sau đăng nhập thật).

**Codex (XC1, XC2, XC3):**
- Sandbox lồng của Codex (`workspace-write`, `read-only`, `use_legacy_landlock`) đều lỗi trong bwrap do AppArmor `unpriv_bwrap`. Chỉ `danger-full-access` (thread) và `externalSandbox` (turn) chạy được; bwrap ngoài vẫn chặn ghi ngoài project. Với tài khoản sandbox: `thread/start` dùng `sandbox: "danger-full-access"`, `turn/start` thử `sandboxPolicy: {type: "externalSandbox", networkAccess: "enabled"}`, GIỮ `approvalPolicy: "on-request"` + `approvalsReviewer: "user"` (chế độ hỏi vẫn hỏi; hành vi hỏi quyền thực tế chưa kiểm chứng, cần live sau khi người dùng đăng nhập).
- Đăng nhập ChatGPT nghe cổng CỐ ĐỊNH `127.0.0.1:1455`: hai app-server đăng nhập cùng lúc sẽ cướp cổng và hủy ngầm phiên trước. `codex_auth` phải KHÓA TUẦN TỰ đăng nhập giữa Main và mọi tài khoản sandbox (một phiên đăng nhập tại một thời điểm, báo tiếng Việt "Đang có phiên đăng nhập khác" cho phiên sau). Chỉ dựa vào `account/read` để biết đã đăng nhập; `model/list` vẫn trả model khi chưa đăng nhập nên KHÔNG dùng để suy trạng thái.
- `cli_auth_credentials_store` mặc định `file`: không cần D-Bus/keyring. Đặt `use_keyring=false`, lọc `OPENAI_*`/`CODEX_*` khỏi env, profile ngoài `/tmp`.
- Gieo `<profile>/home/.codex/config.toml` với `[mcp_servers.muop-agent]` + `[mcp_servers.muop-agent.env] PORT=...`.
- `codex sandbox` không có subcommand `linux` ở 0.179.0.
