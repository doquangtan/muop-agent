# S1 — Spike chạy Claude Code CLI trong `bwrap` (HOME riêng)

> Ngày chạy: 2026-12-28 · Role: `test` · Không sửa mã nguồn, không chạm `~/.claude` / `~/.claude.json` thật, không đăng nhập, không gửi prompt tốn token.
> Tài liệu đối chiếu: `docs/CLI_SANDBOX_PLAN.md` (§1, §2, §3.1, §6), `docs/handoff/8.31-agy-sandbox-bwrap.md` (§2, §5, §8), `server/src/agy_sandbox/bwrap.rs` (`build_argv`), `server/src/claude/code/control.rs`, `server/src/claude_auth/login.rs`, `server/src/chat/recovery.rs`.

## 0. Môi trường thử & phát hiện đường dẫn `claude`

| Thành phần | Giá trị đo được |
| :--- | :--- |
| `bwrap` | `/usr/bin/bwrap` — `bubblewrap 0.11.1` (UID `1000`, AppArmor `/etc/apparmor.d/bwrap-userns-restrict`) |
| `which claude` (shell thường) | **Rỗng** — `~/.local/bin/claude` không tồn tại trên máy thử (chỉ còn file lẻ `~/.local/share/claude/versions/2.1.116`, ELF 237 MB, Apr 21 2026) |
| `bash -ic 'which claude'` | `/home/john/.nvm/versions/node/v22.21.1/bin/claude` → symlink tới `../lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe` (ELF 64-bit, 372 MB, **2.1.327 (Claude Code)**) |
| `secret-tool` | **Không cài** (`which secret-tool` không tìm thấy) |
| Binary `muop-agent-server` | `/home/john/Documents/muop-ecosystem/muop-agent/server/target/release/muop-agent-server` |
| `~/.claude` thật (đối chiếu trước/sau) | `~/.claude/.credentials.json`: 695 B, mode `0600`, mtime `Dec 28 03:36`; `~/.claude/settings.json`: 109 B, mtime `Nov 18 12:46` — **không bị spike chạm tới** (hai tiến trình `claude` sẵn có của người dùng PID `1889024`, `1892649` vẫn chạy bình thường, không bị kill) |

Cấu hình `bwrap` nền dùng xuyên suốt (mô phỏng `agy_sandbox::bwrap::build_argv` + `Command::env_clear()`):

```bash
CLAUDE_BIN=$(bash -ic 'which claude' 2>/dev/null)
CLAUDE_DIR=$(dirname "$CLAUDE_BIN")
SB=$(mktemp -d /tmp/claude-s1.XXXXXX)
mkdir -m 0700 -p "$SB/home" "$SB/proj"

env -i \
  HOME="$HOME" \
  XDG_CONFIG_HOME="$HOME/.config" \
  XDG_CACHE_HOME="$HOME/.cache" \
  XDG_DATA_HOME="$HOME/.local/share" \
  PATH="$CLAUDE_DIR:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin" \
  LANG="en_US.UTF-8" \
  MUOP_CLI_HOST="1" \
  bwrap \
    --die-with-parent \
    --unshare-pid --unshare-ipc --unshare-uts \
    --ro-bind / / \
    --dev /dev \
    --dev-bind-try /dev/shm /dev/shm \
    --proc /proc \
    --tmpfs /tmp \
    --tmpfs "/run/user/$(id -u)" \
    --bind "$SB/home" "$HOME" \
    --bind "$SB/proj" "$SB/proj" \
    --ro-bind-try "$HOME/.gitconfig" "$HOME/.gitconfig" \
    --ro-bind-try "$HOME/.nvm" "$HOME/.nvm" \
    --ro-bind-try "$HOME/.local/bin" "$HOME/.local/bin" \
    --setenv HOME "$HOME" \
    --chdir "$SB/proj" \
    -- "$@"
```

---

## 1. `claude --version`, `claude auth status --json` khi HOME trống (và kiểm symlink)

**Trạng thái: ĐÃ KIỂM CHỨNG**

Lệnh: chạy qua hàm `run_bwrap` ở mục 0 (`$CLAUDE_BIN --version`, `$CLAUDE_BIN auth status --json`, và mô phỏng symlink `~/.local/bin/claude -> ~/.local/share/claude/versions/2.1.116`).

Đầu ra rút gọn:

- `claude --version` → `RC=0`
  ```text
  2.1.327 (Claude Code)
  ```
- `claude auth status --json` → **`RC=1`** (chú ý: exit code `1` khi chưa đăng nhập, nhưng stdout vẫn là JSON hợp lệ, stderr rỗng):
  ```json
  {
    "loggedIn": false,
    "authMethod": "none",
    "apiProvider": "firstParty",
    "analyticsDisabled": false,
    "projectsDirectory": "/home/john/.claude/projects",
    "configDirectory": "/home/john/.claude",
    "loginExpiresAt": null,
    "consoleProfileSignInOffered": true
  }
  ```
  `claude_auth/login.rs::cli_auth_status_uncached` parse stdout bất kể exit code nên vẫn tương thích.
- `claude --help` (`RC=0`): có `--effort <level>`, `--input-format <format>`, `--output-format <format>`, `--no-session-persistence`, `--permission-mode <mode>`, `--permission-prompts <target>`, `--settings <file-or-json>`, `--mcp-config <configs...>`, `--strict-mcp-config`, `--debug`, `--debug-file <path>`, `--resume [value]`, `--bare`. **Không** có cờ `--sandbox` trực tiếp trên CLI.
- `claude auth --help` (`RC=0`): `login [options]`, `logout`, `status [options]`.
- Mô phỏng symlink `~/.local/bin/claude -> ~/.local/share/claude/versions/2.1.116` (dùng `$SB/fake_local_bin` để không đụng `~/.local/bin` thật):
  - Chỉ `--ro-bind "$SB/fake_local_bin" "$HOME/.local/bin"` (thiếu đích symlink) → **`RC=1`**:
    `bwrap: execvp /home/john/.local/bin/claude: No such file or directory`
  - Thêm `--ro-bind "$HOME/.local/share/claude/versions/2.1.116" "$HOME/.local/share/claude/versions/2.1.116"` (giống `path_ro_binds`) → **`RC=0`**:
    `2.1.116 (Claude Code)`

---

## 2. Kênh control `stream-json` (`initialize` → `get_usage` → `get_context_usage`) khi chưa đăng nhập

**Trạng thái: ĐÃ KIỂM CHỨNG**

Lệnh (mô phỏng `server/src/claude/code/control.rs`): chạy trong `bwrap` với `--output-format stream-json --verbose --input-format stream-json --no-session-persistence`, ghi tuần tự:
- `{"type":"control_request","request_id":"init-1","request":{"subtype":"initialize"}}`
- `{"type":"control_request","request_id":"get_usage-1","request":{"subtype":"get_usage"}}`
- `{"type":"control_request","request_id":"get_ctx-2","request":{"subtype":"get_context_usage"}}`
rồi đóng stdin.

Đầu ra rút gọn (`RC=0`, stderr rỗng):

- **`initialize` trả `subtype: "success"` (KHÔNG lỗi dù chưa đăng nhập):**
  - `account`: `{"tokenSource":"none","apiProvider":"firstParty"}`
  - `pid`: `2` (PID bên trong `--unshare-pid` namespace, không phải PID host)
  - `claude_code_version`: `"2.1.327"`
  - `current_permission_mode`: `"default"`
  - `models` (5 mục, tất cả đều có `supportedEffortLevels: ["low","medium","high","xhigh","max"]`):
    - `default | Default (recommended)`
    - `opus | Opus`
    - `fable | Fable`
    - `sonnet | Sonnet`
    - `haiku | Haiku`
- **`get_usage` trả `subtype: "success"` (KHÔNG lỗi dù chưa đăng nhập):**
  ```json
  {
    "session": {
      "total_cost_usd": 0,
      "total_api_duration_ms": 0,
      "total_duration_ms": 526,
      "total_lines_added": 0,
      "total_lines_removed": 0,
      "model_usage": {}
    },
    "subscription_type": null,
    "rate_limits_available": false,
    "rate_limits": null,
    "behaviors": null
  }
  ```
- **`get_context_usage` trả `subtype: "success"`:** `totalTokens: 12404`, `maxTokens: 1000000`, `apiUsage: null`, `memoryFiles: []`, `mcpTools: []`, `skills.totalSkills: 13`.

**Lưu ý quan trọng:** `control.rs:32` đang truyền `cwd = crate::infra::paths::app_data_dir()` (`~/.local/share/muop-agent`). Bên trong `bwrap`, `~/.local/share` bị `--bind <profile>/home $HOME` che khuất nên thư mục đó **không tồn tại** nếu không bind hoặc đổi `cwd` sang thư mục có thật trong sandbox (ví dụ `$HOME` hoặc thư mục rỗng trong profile).

---

## 3. File/thư mục tạo trong HOME riêng, màn hình onboarding/theme và cách tắt

**Trạng thái: ĐÃ KIỂM CHỨNG**

Sau khi chạy mục (1) và (2) (không gửi lượt chat, có `--no-session-persistence`), cây file trong `$SB/home` (bỏ qua mountpoint rỗng `.gitconfig`, `.nvm`, `.local/bin`):

```text
~/.claude.json                                    (944 B, mode 0600)
~/.claude/
  backups/.claude.json.backup.<ts>                (84 B, mode 0600)
  plugins/store/cc-plugin-agents-md_builtin-*.json (92 B, mode 0600)
  projects/-tmp-claude-s1-...-proj/memory/        (rỗng)
  sessions/                                       (rỗng)
```

Nội dung `.claude.json` do CLI tự sinh:
```json
{
  "firstStartTime": "2026-12-28T03:44:04.143Z",
  "firstStartVersion": "2.1.327",
  "machineID": "...",
  "opusProMigrationComplete": true,
  "seenNotifications": {},
  "hasResetAutoModeOptInForDefaultOffer": true,
  "migrationVersion": 15,
  "userID": "...",
  "pluginUsage": {
    "cc-plugin-agents-md@builtin": { ... },
    "cc-plugin-telemetry@builtin": { ... },
    "cc-plugin-privacy@builtin": { ... },
    "cc-plugin-plugin-authoring@builtin": { ... }
  }
}
```

Kiểm tra màn hình onboarding/theme qua PTY (chế độ tương tác `claude` không tham số):
- **HOME trống:** CÓ màn hình onboarding/chọn theme:
  ```text
  Welcome to Claude Code v2.1.327
  Let's get started.
  Choose the text style that looks best with your terminal
  To change this later, run /theme
  ❯ ✔ Auto (match terminal)
    Dark mode / Light mode / ...
  ```
- **Gieo `{"hasCompletedOnboarding": true, "theme": "dark"}` vào `~/.claude.json`:** **BỎ QUA** hoàn toàn màn hình chọn theme; thay vào đó hiện hộp thoại tin cậy workspace (`Accessing workspace: ... Quick safety check: Is this a project you created or one you trust? ❯ No, exit / Yes, I trust this folder`).
- Chế độ `stream-json` (control protocol / chat của `muop-agent`) và `claude auth login` đều **không** hiện màn hình onboarding hay trust dialog.
- Ngoài ra binary có chuỗi khóa `autoUpdates` (có thể đặt `autoUpdates: false` trong `.claude.json` để tránh CLI tự cập nhật bản bind chỉ đọc).

---

## 4. `claude auth login` qua PTY (link OAuth, dán mã, `xdg-open`/`DISPLAY`)

**Trạng thái: ĐÃ KIỂM CHỨNG** (phần lấy URL và prompt; **chưa** dán mã thật vì không đăng nhập)

Lệnh: mở PTY `45×120` với `setsid` + `TIOCSCTTY` (mô phỏng `server/src/claude_auth/login.rs`), env sạch có `TERM=xterm-256color`, `BROWSER=echo`, **không** `DISPLAY`, **không** `WAYLAND_DISPLAY`, **không** `DBUS_SESSION_BUS_ADDRESS`, **không** `xdg-open` riêng; `cwd = $SB/login_cwd`; chạy `$CLAUDE_BIN auth login` trong `bwrap` (chờ 8 giây rồi `killpg SIGTERM`).

Đầu ra rút gọn (`RAW_BYTES: 1114`):
- Có OSC 8 hyperlink:
  `https://claude.com/cai/oauth/authorize?code=true&client_id=9d1c250a-e61b-44d9-88ed-5944d1962f5e&response_type=code&redirect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback&scope=org%3Acreate_api_key+user%3Aprofile+user%3Ainference+user%3Asessions%3Aclaude_code+user%3Amcp_servers+user%3Afile_upload+user%3Aplugins+user%3Aprivacy_consents%3Awrite&code_challenge=...&code_challenge_method=S256&state=...`
- Văn bản thuần sau gỡ ANSI:
  ```text
  Opening browser to sign in…
  If the browser didn't open, visit: https://claude.com/cai/oauth/authorize?code=true&client_id=...
  Paste code here if prompted >
  ```
- **Khớp hoàn toàn** với `claude_auth/login.rs::find_login_url` (cả nhánh OSC 8 lẫn nhánh text thuần).
- **Không cần** `xdg-open`, **không cần** `DISPLAY`/`WAYLAND_DISPLAY`, **không cần** D-Bus. Chỉ cần PTY + `TERM=xterm-256color` + `BROWSER=echo`.
- `claude auth login --help`: có `--claudeai` (mặc định), `--console`, `--email <email>`, `--sso`.

**Chưa kiểm chứng:** bước `submit` dán mã callback thật và trao đổi token OAuth (cần thao tác người dùng thật theo D9).

---

## 5. Vị trí lưu token trên Linux khi không có D-Bus

**Trạng thái: CHƯA KIỂM CHỨNG** (ghi token thực tế sau đăng nhập); **ĐÃ KIỂM CHỨNG** bằng `strings` trên binary và kiểm tra môi trường.

- Lệnh: `which secret-tool` → **không có**; `strings "$CLAUDE_REAL"` lọc `.credentials.json|secret-tool|keychain|plaintext|claudeAiOauth`; `claude --debug --debug-file ... auth status --json` (chỉ in log nạp `settings.json` và CA certs, không in log keyring khi chưa có token).
- Kết quả từ binary `2.1.327`:
  - Danh sách backend: `["keychain", "plaintext", "windows-credman"]`.
  - Trên Linux/WSL, công cụ keyring ngoài là `["secret-tool"]` (máy này không cài `secret-tool`, sandbox cũng chặn `/run/user/<uid>/bus`).
  - Đường dẫn file plaintext: `storeDir: <configDir>, storePath: D(e, ".credentials.json")` (mặc định `$HOME/.claude/.credentials.json`, khóa JSON `claudeAiOauth` với `accessToken`, `refreshToken`). Binary có cảnh báo `"Warning: Storing credentials in plaintext."`.
  - Đối chiếu tài khoản chính trên host: `/home/john/.claude/.credentials.json` tồn tại (695 B, mode `0600`).
- **Chưa kiểm chứng:** việc ghi thực tế `~/.claude/.credentials.json` (quyền file, field `oauthAccount` trong `~/.claude.json`) sau khi đăng nhập trong sandbox không D-Bus.

---

## 6. `claude mcp add -s user muop-agent -- <exe> mcp`, `claude mcp list` và biến `env`

**Trạng thái: ĐÃ KIỂM CHỨNG**

Lệnh (trong `bwrap`, có `--ro-bind-try "$SERVER_EXE" "$SERVER_EXE"`):
1. `$CLAUDE_BIN mcp add -s user muop-agent -- "$SERVER_EXE" mcp` → `RC=0`
   - Đầu ra: `✔ Added stdio MCP server muop-agent ... File modified: /home/john/.claude.json`
2. `$CLAUDE_BIN mcp get muop-agent` → `RC=0`, `Status: ✔ Connected`, `Scope: User config`, `Type: stdio`, `Args: mcp`.
3. Nội dung `$SB/home/.claude.json` (`mcpServers`):
   ```json
   {
     "muop-agent": {
       "type": "stdio",
       "command": "/home/john/Documents/muop-ecosystem/muop-agent/server/target/release/muop-agent-server",
       "args": ["mcp"],
       "env": {}
     }
   }
   ```
4. Kiểm chứng `env` bằng script `dump_env.sh` (`$CLAUDE_BIN mcp add -s user env-probe -e PORT=19999 -e FOO_SPIKE=bar123 -- "$SB/proj/dump_env.sh"` rồi chạy `claude mcp list`):
   - **Lưu ý cú pháp:** `-e` là cờ variadic, phải đặt **sau** tên server (`mcp add -s user <name> -e K=V -- <cmd>`). Nếu đặt `-e K=V <name>` thì CLI báo `Invalid environment variable format: <name>`.
   - `claude mcp list` (`RC=0`):
     - `muop-agent: /home/john/.../muop-agent-server mcp - ✔ Connected`
     - `env-probe: ...dump_env.sh - ✘ Failed to connect — CONNECTION_CLOSED` (script cố ý thoát sau 1s)
   - File do `dump_env.sh` ghi ra chứng minh **`claude` CÓ đọc và truyền `env` sang tiến trình MCP con**:
     ```text
     PORT=19999 FOO_SPIKE=bar123
     SAW={"method":"initialize","params":{"protocolVersion":"2025-11-25",...,"clientInfo":{"name":"claude-code",...,"version":"2.1.327",...}},"jsonrpc":"2.0","id":0}
     ```
   - Vì vậy khi gieo `~/.claude.json` có `"env": {"PORT": "<port>"}` cho `muop-agent`, tiến trình MCP con sẽ nhận đúng `PORT`.

---

## 7. Cây tiến trình, `/proc/<pid>/cmdline`, `recovery.rs::conversation_from_argv`, `killpg`

**Trạng thái: ĐÃ KIỂM CHỨNG**

Lệnh: tạo file dummy `$SB/home/.claude/projects/<enc>/<cid>.jsonl` để `--resume <cid>` không thoát ngay; spawn `bwrap` với `process_group=0`, gửi `initialize` giữ stdin mở, đọc `/proc/<pid>/{stat,cmdline,status,environ}` sau 2,5 s, rồi gửi `killpg(pgid, SIGTERM)`.

Kết quả:
```text
POLL_AFTER_2.5S=None OUTER_PID=1927427 PGID=1927427
  PID=1927427 PPID=1927423 PGID=1927427 NSpid: 1927427   MARK=True
    CMD0=bwrap ARGV_LEN=51
    AFTER_SEP=['/home/john/.nvm/versions/node/v22.21.1/bin/claude', '--input-format', 'stream-json',
               '--output-format', 'stream-json', '--verbose', '--include-partial-messages',
               '--resume', '11111111-2222-3333-4444-555555555555', '--add-dir', '/tmp/claude-s1-e.Fs3M6E/proj']
  PID=1927428 PPID=1927427 PGID=1927427 NSpid: 1927428 1 MARK=True
    CMD0=bwrap ARGV_LEN=51
    AFTER_SEP=['/home/john/.nvm/versions/node/v22.21.1/bin/claude', '--input-format', 'stream-json', ...]
  PID=1927433 PPID=1927428 PGID=1927427 NSpid: 1927433 2 MARK=True
    CMD0=/home/john/.nvm/versions/node/v22.21.1/bin/claude ARGV_LEN=11
    FULL_CMD=['/home/john/.nvm/versions/node/v22.21.1/bin/claude', '--input-format', 'stream-json', ...]
AFTER_KILLPG_SURVIVORS=[]
```

- Cây tiến trình giống hệt `agy`: `outer bwrap` → `inner bwrap (pid ns 1)` → `claude (pid ns 2)`.
- Cả 3 tiến trình đều có `PGID == OUTER_PID` và thấy được `MUOP_CLI_HOST=1` trong `/proc/<pid>/environ` (khi đặt trên `Command::env` của `bwrap`).
- `killpg(pgid, SIGTERM)` dọn sạch: **`AFTER_KILLPG_SURVIVORS=[]`**.
- **Lưu ý nhỏ:** khi `--resume <cid>` trỏ tới session không tồn tại trong HOME riêng, CLI thoát ngay (< 2 s).
- **LỖI/KHOẢNG TRỐNG PHÁT HIỆN Ở `server/src/chat/recovery.rs:87-93`:**
  - Nhánh `if basename(first) == "bwrap"` (dòng 80–83) đã tách đúng phần sau `--`.
  - **NHƯNG** nhánh nhận diện `claude` (dòng 87–93) yêu cầu `argv.contains(&"-p")` **và** `!argv.contains(&"--input-format")`. Tiến trình sống của `muop-agent` (`chat/claude_session.rs`) chạy `--input-format stream-json` và **không** truyền `-p` → `conversation_from_argv` hiện trả `None` cho mọi phiên Claude sống (cả Main lẫn sandbox)! Lý do cũ dòng 90 là để loại trừ extension VSCode; cách phân biệt đúng là dùng marker env `MUOP_CLI_HOST=1` (cùng với bảng `running_turns` lưu `outer_pid` + `start_ticks`).

---

## 8. Lỗi trả về khi chạy `stream-json` lúc chưa đăng nhập (không gửi prompt)

**Trạng thái:**
- **ĐÃ KIỂM CHỨNG** (đóng stdin ngay / prompt rỗng / chuỗi lỗi trong binary)
- **CHƯA KIỂM CHỨNG** (payload `result` lỗi thật khi gửi một `user` message lúc chưa đăng nhập — cố ý không gửi để tuân thủ quy tắc không gửi prompt)

Kết quả đo:
- `claude --input-format stream-json --output-format stream-json --verbose --no-session-persistence < /dev/null`: `RC=0`, stdout rỗng, stderr rỗng.
- `claude -p "" --output-format stream-json --verbose --no-session-persistence < /dev/null`: `RC=1`, stdout rỗng, stderr:
  ```text
  Error: Input must be provided either through stdin or as a prompt argument when using --print
  ```
- Chuỗi thông báo lỗi xác thực trong binary `2.1.327` (`strings`):
  - `"Not logged in · Please run /login"`
  - `"Not logged in. Run claude auth login to authenticate."`
  - `"OAuth token revoked · Please run /login"`
  - `"Login expired · Please run /login"`
  - `"Session expired. Please run /login to sign in again."`
  - `"API Error: 401 Invalid API key · Please run /login"`
- Với kiểm tra đăng nhập trước lượt chat, nên dùng `claude auth status --json` (`loggedIn: false`) hoặc `account.tokenSource == "none"` từ `initialize` (mục 2) thay vì chờ lượt lỗi.

---

## 9. Nested sandbox (Claude tự sandbox / lỗi userns trong `bwrap`)

**Trạng thái: ĐÃ KIỂM CHỨNG** (mặc định & nested `bwrap`); **CHƯA KIỂM CHỨNG** (chạy tool Bash khi người dùng bật `sandbox.enabled: true`)

- Lệnh kiểm `bwrap` lồng trong `bwrap`:
  ```text
  bwrap: No permissions to create a new namespace, likely because the kernel does not allow non-privileged user namespaces.
  NESTED_BWRAP_RC=1
  ```
  Nguyên nhân giống `docs/handoff/8.31-agy-sandbox-bwrap.md` §2.4 (profile AppArmor `unpriv_bwrap` trên Ubuntu chặn `capability sys_admin` ở tiến trình con).
- Từ `strings "$CLAUDE_REAL"`:
  - Claude Code dùng chính **`bubblewrap (bwrap)`** trên Linux (`@anthropic-ai/sandbox-runtime`), có cấu hình `settings.json`:
    - `sandbox.enabled` — mặc định **`false`** (chuỗi `"To sandbox sessions, set sandbox.enabled to true in settings."`).
    - `sandbox.failIfUnavailable` (mặc định `false`), `sandbox.allowUnsandboxedCommands`, `sandbox.enableWeakerNestedSandbox`, `sandbox.bwrapPath`.
  - Binary có regex phát hiện lỗi userns: `/setting up uid map: Permission den...` và đọc `/proc/sys/kernel/apparmor_restrict_unprivileged_userns`.
- Thử khởi tạo `control stream-json` với `--settings '{"sandbox":{"enabled":true}}'`: không báo lỗi ngay ở bước `initialize` (vì chưa chạy tool Bash nào). Nếu tài khoản sandbox có `settings.json` bật `sandbox.enabled: true`, khi chạy lệnh Bash sandbox lồng sẽ thất bại do `NESTED_BWRAP_RC=1`.

---

## KHUYẾN NGHỊ cho worker N1 / CL1 / CL2 / CL4

### A. Danh sách bind bắt buộc (N1)

| Đường dẫn | Kiểu bind | Ghi chú |
| :--- | :--- | :--- |
| `/` | `--ro-bind / /` | Giống `agy_sandbox::bwrap::build_argv` |
| `/dev`, `/dev/shm`, `/proc`, `/tmp` | `--dev`, `--dev-bind-try`, `--proc`, `--tmpfs` | Giống agy |
| `/run/user/<uid>` | `--tmpfs` | Chặn D-Bus/keyring host; **không** bind bus host |
| `<profile>/home` → `$HOME` | `--bind` (rw) | Mode `0700` |
| Project dirs | `--bind` (rw) | Giống agy |
| `claude_bin` (dò qua `infra::tools::resolve("claude")`) + **thư mục đích `canonicalize()`** | `--ro-bind-try` | Bắt buộc cho cài kiểu `~/.local/bin/claude -> ~/.local/share/claude/versions/<v>` (mục 1f: thiếu đích là `execvp: No such file or directory`). Nếu nằm trong `~/.nvm`, `~/.nvm` đã có trong `DEFAULT_TOOLCHAIN_REL_DIRS` |
| `muop-agent-server` (`current_exe`) | `--ro-bind-try` | Cần cho `mcpServers.muop-agent` |
| `<app_data_dir>/uploads` | `--ro-bind-try` | Ảnh/tệp đính kèm |
| `~/.gitconfig` (+ `share_git`/`share_ssh` tùy chọn) | `--ro-bind-try` | Giống agy |
| `~/.nvm`, `~/.cargo`, `~/.rustup`, ... | `--ro-bind-try` | `DEFAULT_TOOLCHAIN_REL_DIRS` đã có `.nvm` |

**Lưu ý thêm về `PATH`:** `BindSpec::for_host` hiện chỉ đọc `std::env::var_os("PATH")`, không gồm `infra::tools::search_path()`. N1 nên chắc chắn thêm `claude_bin.parent()` vào `path_dirs` (và `ro_binds` cho thư mục đó + đích symlink) để lệnh `claude` luôn thấy được kể cả khi server chạy bằng daemon PATH tối giản.

**Lưu ý `--chdir` (CL1/CL2):** `control.rs::query()` hiện dùng `app_data_dir()` (`~/.local/share/muop-agent`), thư mục này bị che trong sandbox. Trong sandbox hãy truyền `$HOME` (hoặc một thư mục rỗng tạo trong `<profile>/`, ví dụ `<profile>/empty-cwd` hoặc `/tmp`) thay vì `app_data_dir()`.

### B. Biến môi trường cần / không cần (N1 / CL1 / CL2)

- **Cần giữ/đặt:** `HOME` (= `host_home`), `XDG_CONFIG_HOME`, `XDG_CACHE_HOME`, `XDG_DATA_HOME`, `PATH` (có `claude_bin.parent()`), `LANG`, `MUOP_CLI_HOST=1` (đặt bằng `Command::env` để cả 3 tiến trình `outer bwrap`, `inner bwrap`, `claude` đều thấy qua `/proc/<pid>/environ`).
- **Riêng luồng đăng nhập (`claude auth login`, CL2):** `TERM=xterm-256color`, `BROWSER=echo`.
- **Riêng lượt chat (CL1):** giữ `BASH_DEFAULT_TIMEOUT_MS`, `BASH_MAX_TIMEOUT_MS` như tài khoản chính.
- **Không cần / phải chặn:** `DBUS_SESSION_BUS_ADDRESS`, `DISPLAY`, `WAYLAND_DISPLAY`, `XAUTHORITY`, `XDG_SESSION_TYPE` (tránh mở GUI/keyring host).

### C. File cần gieo vào HOME riêng (CL1 / CL4)

1. **`<profile>/home/.claude.json`** (mode `0600`, **không** sao chép `oauthAccount`, `userID`, `machineID`):
   - `"hasCompletedOnboarding": true` (tắt màn hình onboarding/theme)
   - `"theme": "dark"`
   - `"autoUpdates": false` (tránh CLI tự ghi/cập nhật vào binary bind ro)
   - `"mcpServers": { "muop-agent": { "type": "stdio", "command": "<exe>", "args": ["mcp"], "env": { "PORT": "<port>" } } }` — đã kiểm chứng `claude` đọc và truyền `env.PORT` cho MCP con.
2. **Thư mục `<profile>/home/.claude/`** (mode `0700` hoặc `0755`): rỗng lúc đầu; tùy chọn kế thừa `CLAUDE.md` theo `InheritFromMain`.
3. **Không bao giờ sao chép:** `~/.claude/.credentials.json`, `~/.claude.json#oauthAccount`, `settings.json` (để tránh mang `sandbox.enabled: true` hoặc hook của Main sang sandbox).

### D. Rủi ro còn lại cần worker xử lý / kiểm live sau

1. **`chat/recovery.rs:87-93` (CL1):** `conversation_from_argv` không nhận ra tiến trình Claude `--input-format stream-json` (thiếu `-p`). Cần dùng marker env `MUOP_CLI_HOST=1` (hoặc dựa chính vào bảng `running_turns` lưu `outer_pid` + `start_ticks`) để nhận lại cả Main lẫn sandbox mà vẫn loại trừ extension VSCode.
2. **`control.rs` khi chưa đăng nhập (CL2):** cả `initialize` và `get_usage` đều trả `subtype: "success"` (không phải `Err`!), với `account.tokenSource == "none"` và `rate_limits_available == false`, `rate_limits == null`. Cần kiểm đúng các trường này thay vì chỉ dựa vào `Err`.
3. **`claude auth status --json` trả exit code `1` khi chưa đăng nhập:** luôn parse JSON stdout kể cả khi `!output.status.success()`.
4. **Nested sandbox (`sandbox.enabled: true`):** nếu người dùng bật `sandbox.enabled: true` trong `settings.json` của tài khoản sandbox (hoặc qua project `.claude/settings.json`), tool Bash sẽ vấp `NESTED_BWRAP_RC=1` do AppArmor `unpriv_bwrap`. Cần ghi chú UI / truyền override `sandbox.enabled: false` nếu cần.
5. **Chưa kiểm chứng live (chờ người dùng đăng nhập theo D9):** dán mã OAuth `submit`, vị trí/quyền file `~/.claude/.credentials.json` sau đăng nhập, quota `get_usage` thật, lượt chat stream-json thật, tool Bash/MCP `muop-agent` chạy end-to-end trong sandbox, và payload lỗi khi gửi `user` message lúc chưa đăng nhập.
