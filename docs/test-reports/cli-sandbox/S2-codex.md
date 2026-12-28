# Spike S2 — Chạy `codex app-server` trong sandbox `bwrap`

> Ngày thực hiện: 2026-12-28 (UTC+7)
> Phạm vi: **không sửa mã nguồn**, **không chạm `~/.codex` thật**, **không đăng nhập / không chạy lượt tốn quota**, **không đụng tiến trình `codex app-server` của daemon** (PID `1877678`, ppid `1877311`).
> Tài liệu đối chiếu: `docs/CLI_SANDBOX_PLAN.md` (mục 1, 2, 3.2, 6), `docs/handoff/8.21-provider-codex.md`, `docs/handoff/8.31-agy-sandbox-bwrap.md` (mục 2, 5, 8), `server/src/codex/{mod,process,rpc}.rs`, `server/src/codex_auth/mod.rs`, `server/src/agy_sandbox/bwrap.rs`, `server/src/mcp/install.rs`.

---

## 0. Môi trường thử & phát hiện tiên quyết về symlink binary

| Thành phần | Giá trị quan sát |
| :--- | :--- |
| `which bwrap` | `/usr/bin/bwrap` (`bubblewrap 0.11.1`) |
| `which codex` | `/home/john/.local/bin/codex` (`codex-cli 0.179.0`) |
| `readlink -f $(which codex)` | `/home/john/.codex/packages/standalone/releases/0.179.0-x86_64-unknown-linux-musl/bin/codex` (ELF 64-bit static-pie, ~314 MB) |
| AppArmor | `kernel.apparmor_restrict_unprivileged_userns=0`, có `/etc/apparmor.d/bwrap-userns-restrict` (`unpriv_bwrap`) |
| Daemon đang chạy (giữ nguyên) | PID `1877678` `/home/john/.local/bin/codex app-server` |

### Phát hiện quan trọng về symlink `codex` — **ĐÃ KIỂM CHỨNG**

`ls -la $(which codex)` cho thấy chuỗi symlink hai tầng đi qua `~/.codex`:

```text
/home/john/.local/bin/codex -> /home/john/.codex/packages/standalone/current/bin/codex
realpath: /home/john/.codex/packages/standalone/releases/0.179.0-x86_64-unknown-linux-musl/bin/codex
```

Khi chỉ bind theo kiểu `agy_sandbox::bwrap::path_ro_binds` (`--ro-bind-try ~/.local/bin` + `--ro-bind-try <canonical_target>`), symlink trung gian `~/.codex/packages/standalone/current` bị HOME riêng che mất nên **`/home/john/.local/bin/codex` trở thành symlink treo (dangling)** bên trong sandbox:

```text
# Lệnh kiểm trong bwrap với --ro-bind-try ~/.local/bin + --ro-bind-try $CODEX_REAL
test -e /home/john/.local/bin/codex && echo LINK_OK || echo LINK_DANGLING
test -x "$CODEX_REAL" && echo REAL_OK || echo REAL_FAIL
/home/john/.local/bin/codex --version 2>&1 || echo EXEC_LINK_FAILED

# Đầu ra
rc=0 stdout='LINK_DANGLING\nREAL_OK\n/bin/sh: 1: /home/john/.local/bin/codex: not found\nEXEC_LINK_FAILED'
```

**Hệ quả**: khi spawn Codex trong `bwrap`, phải `canonicalize` binary (`CODEX_REAL`), `--ro-bind <CODEX_REAL> <CODEX_REAL>`, và truyền trực tiếp `<CODEX_REAL>` làm chương trình (không truyền `~/.local/bin/codex`). Lưu ý bwrap sẽ tạo mountpoint rỗng `.codex/packages/standalone/releases/0.179.0-.../bin/codex` (`0B 0o444`) bên trong HOME riêng.

### Khung `bwrap` dùng trong mọi phép thử (giống `agy_sandbox::bwrap::build_argv`)

```bash
bwrap [--die-with-parent] --unshare-pid --unshare-ipc --unshare-uts \
  --ro-bind / / --dev /dev --dev-bind-try /dev/shm /dev/shm \
  --proc /proc --tmpfs /tmp --tmpfs /run/user/1000 \
  --bind "$TMP_HOME" "$HOME" \
  [--bind "$TMP_PROJ" "$TMP_PROJ"] \
  --ro-bind "$CODEX_REAL" "$CODEX_REAL" \
  --setenv HOME "$HOME" \
  -- "$CODEX_REAL" app-server
```

Env: xóa toàn bộ env host (`env_clear()` tương đương), chỉ giữ `HOME`, `XDG_CONFIG_HOME`, `XDG_CACHE_HOME`, `XDG_DATA_HOME`, `PATH`, `LANG` (và biến thử nghiệm riêng nếu có).

---

## 1. Handshake `initialize` + `initialized`, `account/read`, `model/list` khi HOME trống — **ĐÃ KIỂM CHỨNG**

| Bước | Đầu ra rút gọn |
| :--- | :--- |
| `initialize` (`clientInfo.name="muop-agent-spike"`, `capabilities.experimentalApi=true`) + notification `initialized` | `{"id":1,"result":{"userAgent":"muop-agent-spike/0.179.0 (Ubuntu 26.4.0; x86_64) dumb (muop-agent-spike; 0.0.0)","codexHome":"/home/john/.codex","platformFamily":"unix","platformOs":"linux"}}` |
| `account/read` (`{"refreshToken":false}`) | `{"id":2,"result":{"account":null,"userId":null,"requiresOpenaiAuth":true,"workspaceRouting":null}}` |
| `model/list` (`{}`) khi **chưa đăng nhập** | **Thành công (không báo lỗi auth)**, trả **12 model**: `['gpt-6.3-astra', 'gpt-6.2-sol', 'gpt-6.2-astra', 'gpt-6.1-terra', 'gpt-6.1-sol', ...]` |
| `account/rateLimits/read` (`null`) khi chưa đăng nhập | `{"error":{"code":-32600,"message":"codex account authentication required to read rate limits"},"id":4}` |
| `config/read` (`{"includeLayers":false}`) | `cli_auth_credentials_store: "file"`, `approval_policy: null`, `sandbox_mode: null` |

Notification tự phát ngay sau handshake trong `bwrap`:

```json
{"method":"configWarning","params":{"summary":"Codex's Linux sandbox uses bubblewrap and needs access to create user namespaces.","details":null}}
{"method":"remoteControl/status/changed","params":{"status":"disabled","serverName":"ASRock-X99-Taichi-Server",...}}
```

Và trên `stderr`:

```text
2026-12-28T03:44:23.468099Z ERROR codex_app_server: Codex's Linux sandbox uses bubblewrap and needs access to create user namespaces.
```

> Lưu ý: `model/list` trả danh sách model ngay cả khi chưa đăng nhập, vì vậy server **không nên dựa vào `model/list` để suy ra trạng thái đăng nhập**; vẫn phải dựa vào `account/read` (`account != null`). Khớp với `docs/handoff/8.21-provider-codex.md` (chỉ đưa vào `/api/meta` khi đã đăng nhập).

---

## 2. File/thư mục tạo trong HOME riêng & biến môi trường — **ĐÃ KIỂM CHỨNG** (một phần chưa kiểm chứng sau đăng nhập)

### 2.1. Cây file tạo ra trong HOME riêng sau handshake + `thread/start (ephemeral: true)` + `config/batchWrite`

**ĐÃ KIỂM CHỨNG** (trạng thái chưa đăng nhập, không có `sessions/` hay `auth.json` vì chưa chạy lượt non-ephemeral và chưa login):

```text
.cache/
.codex/
  .sandbox_migration          (3B, 0600)
  config.toml                 (67B, 0600 — tạo bởi config/batchWrite)
  installation_id             (36B, 0644)
  goals_1.sqlite{,-shm,-wal}
  logs_2.sqlite{,-shm,-wal}
  memories_1.sqlite{,-shm,-wal}
  queue_1.sqlite{,-shm,-wal}
  state_5.sqlite{,-shm,-wal}
  .tmp/.staging.lock, .tmp/plugins.sync.lock, .tmp/.staging/marketplace-linux-*/...
  skills/.system/             (create-statusline, imagegen, match-settings-to-the-task,
                               openai-docs, review-agent, skill-creator, skill-installer)
  tmp/arg0-linux/
  packages/standalone/releases/0.179.0-x86_64-unknown-linux-musl/bin/codex  (0B, 0444 — mountpoint rỗng do bwrap tạo)
```

Nội dung `.codex/config.toml` sau `config/batchWrite`:

```toml
approval_policy = "on-request"
sandbox_mode = "danger-full-access"
```

- **ĐÃ KIỂM CHỨNG**: `cli_auth_credentials_store` mặc định là `"file"` (không cần D-Bus/keyring).
- **CHƯA KIỂM CHỨNG**: đường dẫn và quyền file `auth.json` sau khi đăng nhập ChatGPT thật, và thư mục `sessions/YYYY/MM/DD/rollout-*.jsonl` sau lượt non-ephemeral thật (cần đăng nhập thật theo D9).

### 2.2. Biến môi trường `CODEX_HOME`, `OPENAI_*`

| Biến | Kết quả thử | Khuyến nghị |
| :--- | :--- | :--- |
| `CODEX_HOME` (không đặt) | Mặc định `$HOME/.codex` (ở đây là `<profile>/home/.codex` qua bind). **ĐÃ KIỂM CHỨNG** | **Khuyến nghị không cần đặt** vì HOME riêng đã bind đúng vào `$HOME` (đường dẫn nhất quán với `scanner/codex_rollout.rs`). |
| `CODEX_HOME` (đặt thủ công, vd `/tmp/.../custom_codex_home`, phải `--bind` rw) | `initialize` trả đúng `"codexHome": "<path>"`, tạo SQLite/skills/`installation_id` trong đó, `.codex` dưới `$HOME` vẫn được tạo. Nếu đặt dưới `/tmp`, stderr cảnh báo: `Cannot create Codex helper binaries because CODEX_HOME resolves to ... under the system temporary directory "/tmp"`. **ĐÃ KIỂM CHỨNG** | Chỉ dùng khi cố ý tách khỏi `$HOME/.codex`; profile thật nằm ở `<app_data>/codex-sandboxes/<id>/home/.codex` (ngoài `/tmp`) nên không dính cảnh báo này. |
| `OPENAI_API_KEY` (giá trị giả `sk-dummy-test-not-real`) | `account/read` vẫn trả `account: null, requiresOpenaiAuth: true` (key không được coi là session ChatGPT hay chưa validate). **ĐÃ KIỂM CHỨNG** | **Bỏ / không kế thừa** `OPENAI_*` và `CODEX_*` của host trong `build_env` (hiện `agy_sandbox::bwrap::build_env` đã lọc bỏ sẵn, chỉ giữ biến an toàn + `extra_env`). Tránh rò API key tài khoản chính sang sandbox. |
| `DBUS_SESSION_BUS_ADDRESS` | Không cần; `cli_auth_credentials_store = "file"`. **ĐÃ KIỂM CHỨNG** | Không bind `/run/user/<uid>/bus`, không đặt env (tương tự D8). |
| `MUOP_CODEX_HOST` (marker riêng) | Không thấy trong host nếu chỉ dùng `--setenv`; đặt qua `Command::env` + `build_env` thì thấy ở outer bwrap, inner bwrap, `codex app-server` và bash con. **ĐÃ KIỂM CHỨNG** | Giống mẫu `MUOP_AGY_HOST`: đặt trên env của `Command` (không qua `--setenv` nếu muốn tránh lộ argv). |

*(Host chạy spike không có biến môi trường `CODEX_*` hay `OPENAI_*` nào.)*

---

## 3. `account/login/start {type: "chatgpt"}`, callback localhost, `account/login/cancel` — **ĐÃ KIỂM CHỨNG**

Lệnh: gửi RPC `{"id":6,"method":"account/login/start","params":{"type":"chatgpt"}}`, kiểm tra `ss -tlnp`, kết nối TCP và HTTP GET giả từ host, sau đó gửi `account/login/cancel`.

| Mục | Kết quả |
| :--- | :--- |
| `authUrl` trả về | `https://auth.openai.com/oauth/authorize?response_type=code&client_id=app_EMoamEEZ73f0CkXaXp7hrann&redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback&code_challenge=...&code_challenge_method=S256&state=...&scope=openid+profile+email+offline_access+api.connectors.read+api.connectors.invoke&id_token_add_organizations=true&codex_cli_simplified_flow=true&originator=muop-agent-spike` |
| Cổng callback localhost | **Cố định `127.0.0.1:1455`** (`/auth/callback`) — `ss -tlnp`: `LISTEN 0 128 127.0.0.1:1455 0.0.0.0:* users:(("codex",pid=...,fd=38))` |
| Trình duyệt/host tới được callback trong sandbox (không `--unshare-net`) | **CÓ**: TCP connect từ host → `SUCCESS`; `GET http://127.0.0.1:1455/auth/callback?state=invalid` → `HTTP 400 b'State mismatch'` |
| `account/login/cancel` | Trả `{"result":{"status":"canceled"}}`, phát notification `account/login/completed {success:false, error:"Login server error: Login was not completed"}`, **đóng ngay cổng `1455`** (TCP connect trả `Connection refused`, `ss` trống) |
| Các phương thức login khác trong schema 0.179.0 | `ApiKey`, `Chatgpt`, **`ChatgptDeviceCode`**, `ChatgptAuthTokens`, `AmazonBedrock`, `AmazonBedrockAccessKeys` (`v2/LoginAccountParams.json`) |

- **CHƯA KIỂM CHỨNG**: hoàn tất OAuth ChatGPT thật bằng trình duyệt (cần thao tác người dùng theo D9) và xác nhận file token sau callback hợp lệ.
- **Lưu ý xung đột cổng `1455`**: xem mục 7 (RẤT QUAN TRỌNG — đăng nhập song song sẽ **hủy ngầm** phiên trước!).

---

## 4. Sandbox lồng trong `bwrap` & giữ hành vi hỏi quyền — **ĐÃ KIỂM CHỨNG** (cơ chế sandbox), **CHƯA KIỂM CHỨNG** (hành vi hỏi quyền của model trong lượt thật)

### 4.1. Cú pháp `codex sandbox` (0.179.0)

`codex sandbox linux -- true` **không hợp lệ** ở bản `0.179.0` (không có subcommand `linux`, nó coi `linux` là tên binary cần exec):

```text
thread 'main' (2) panicked at linux-sandbox/src/linux_run_main.rs:1697:5:
Failed to execvp linux: No such file or directory (os error 2)
```

Cú pháp đúng là `codex sandbox [OPTIONS] -- <COMMAND>...`.

### 4.2. Kết quả chạy sandbox lồng trong `bwrap`

| Phép thử | `rc` | Đầu ra rút gọn |
| :--- | :---: | :--- |
| `codex sandbox -- /bin/true` | **1** | `bwrap: No permissions to create a new namespace, likely because the kernel does not allow non-privileged user namespaces.` |
| `codex sandbox -c 'sandbox_mode="workspace-write"' -- /bin/sh -c "echo ok"` | **1** | cùng lỗi `bwrap: No permissions to create a new namespace` |
| `codex sandbox -c 'sandbox_mode="read-only"' -- /bin/true` | **1** | cùng lỗi `bwrap: No permissions to create a new namespace` |
| `codex sandbox --disable use_linux_sandbox_bwrap -- /bin/true` | **1** | cùng lỗi (`use_linux_sandbox_bwrap` đã bị `removed` ở 0.179.0) |
| `codex sandbox --enable use_legacy_landlock -c 'sandbox_mode="workspace-write"' -- /bin/sh -c "echo LANDLOCK_OK"` | **101** | `panic at linux-sandbox/src/linux_run_main.rs:311:9: filesystem-restricted execution requires bubblewrap to isolate app-server sockets` |
| `codex sandbox -c 'sandbox_mode="danger-full-access"' -- /bin/true` | **0** | thành công, không lỗi |

Bằng chứng kernel AppArmor (`journalctl -k --since "2 minutes ago"`):

```text
apparmor="DENIED" operation="capable" class="cap" profile="unpriv_bwrap" pid=1920193 comm="bwrap" capability=21  capname="sys_admin"
apparmor="DENIED" operation="capable" class="cap" profile="unpriv_bwrap" pid=1923537 comm="bwrap" capability=21  capname="sys_admin"
```

Khớp 100% nguyên nhân đã ghi ở `docs/handoff/8.31-agy-sandbox-bwrap.md` mục 2.4 (`unpriv_bwrap` chặn `CAP_SYS_ADMIN` của tiến trình con). **Legacy landlock cũng không cứu được** vì Codex 0.179.0 bắt buộc bwrap cho chế độ giới hạn filesystem.

### 4.3. So sánh `thread/start` và `command/exec` qua RPC `app-server` trong `bwrap`

| RPC | Kết quả |
| :--- | :--- |
| `thread/start {cwd, approvalPolicy:"on-request", sandbox:"workspace-write", ephemeral:true}` | **Chấp nhận lúc tạo thread** (chưa spawn lệnh nên chưa lỗi ngay) |
| `thread/start {cwd, approvalPolicy:"on-request", sandbox:"danger-full-access", ephemeral:true}` | Chấp nhận |
| `thread/start {cwd, approvalPolicy:"untrusted", sandbox:"danger-full-access", ephemeral:true}` | Chấp nhận (`AskForApproval` hỗ trợ `"untrusted" \| "on-request" \| "never" \| {granular: ...}`) |
| `thread/start {cwd, approvalPolicy:"on-request", sandbox:"external-sandbox", ephemeral:true}` | **Lỗi `-32600`**: `unknown variant external-sandbox, expected one of read-only, workspace-write, danger-full-access` |
| `command/exec` với `sandboxPolicy: {"type":"workspaceWrite","networkAccess":false}` | `exitCode: 1`, `stderr: "bwrap: No permissions to create a new namespace..."` |
| `command/exec` với `sandboxPolicy: {"type":"readOnly"}` | `exitCode: 1`, `stderr: "bwrap: No permissions to create a new namespace..."` |
| `command/exec` với `sandboxPolicy: {"type":"workspaceWrite"}` + `--enable use_legacy_landlock` | `exitCode: 101`, panic `filesystem-restricted execution requires bubblewrap...` |
| `command/exec` với `sandboxPolicy: {"type":"dangerFullAccess"}` | `exitCode: 0`, `stdout: "HELLO_FROM_EXEC\n1000\n"`. Ghi trong project rw: **`ok`**. Ghi `/var/tmp/muop-should-fail` (ngoài bind): **`Read-only file system`** (bwrap ngoài vẫn chặn!) |
| `command/exec` với `sandboxPolicy: {"type":"externalSandbox","networkAccess":"enabled"}` | `exitCode: 0`, `stdout: "EXT_SB_OK\ntouch: cannot touch '/var/tmp/x': Read-only file system\n"` |
| `command/exec` với `sandboxPolicy: {"type":"externalSandbox","networkAccess":"restricted"}` | `exitCode: 0`, `stdout: "EXT_SB_RESTR\n"` |

### 4.4. Kết luận & đề xuất giữ hành vi hỏi quyền khi tắt sandbox lồng

1. **Kết luận rõ ràng**: trong `bwrap` trên máy Ubuntu có AppArmor `unpriv_bwrap`, **mọi chế độ sandbox nội bộ của Codex (`workspace-write`, `read-only`, kể cả `use_legacy_landlock`) đều thất bại khi thực thi lệnh**. Lớp cô lập filesystem thực tế là `bwrap` ngoài (`--ro-bind / /`, chỉ project và HOME riêng là rw).
2. **Cách truyền policy cho tài khoản sandbox**:
   - `thread/start` / `thread/resume`: dùng `sandbox: "danger-full-access"` (enum hợp lệ duy nhất không cần bwrap lồng).
   - `turn/start`: có thể dùng `sandboxPolicy: {"type": "externalSandbox", "networkAccess": "enabled"}` (được schema 0.179.0 định nghĩa riêng cho trường hợp đã bọc sandbox ngoài; cả `enabled` và `restricted` đều chạy được) **hoặc** `{"type": "dangerFullAccess"}`. Nên ưu tiên thử `externalSandbox` khi kiểm thử live để xem Codex có coi môi trường là đã cô lập đúng ngữ nghĩa không.
   - Không ghi `sandbox_mode = "danger-full-access"` vào `config.toml` dùng chung nếu chỉ muốn áp cho sandbox — mỗi tài khoản có `config.toml` riêng hoặc truyền thẳng ở `thread/start` + `turn/start`.
3. **Cách giữ nguyên hành vi hỏi quyền (`ask` vs `full`)**:
   - Ở chế độ `full`: `approvalPolicy: "never"`, `approvalsReviewer` mặc định.
   - Ở chế độ `ask`: **giữ `approvalPolicy: "on-request"`** (kế thừa D6) và đặt rõ `approvalsReviewer: "user"` (theo schema 0.179.0: `"user"` ép duyệt thủ công thay vì `"auto_review"` tự duyệt bằng subagent trên một số phiên OpenAI).
   - **Cảnh báo rủi ro**: với `workspace-write`, lỗi chạm biên sandbox ngoài cwd tự kích hoạt yêu cầu xin duyệt (`requestApproval`). Khi tắt sandbox lồng (`danger-full-access` / `externalSandbox`), việc có hỏi quyền hay không phụ thuộc hoàn toàn vào đánh giá của model (`on-request`) hoặc chính sách `"untrusted"` (hỏi chặt hơn, hiện có trong schema `AskForApproval`). Vì không được chạy lượt tốn quota, **hành vi `requestApproval` thực tế giữa `on-request` vs `untrusted` với `externalSandbox`/`danger-full-access` là CHƯA KIỂM CHỨNG** — cần test live sau khi đăng nhập (D9).

---

## 5. MCP của Codex (`config.toml`, `codex mcp add/list`) — **ĐÃ KIỂM CHỨNG**

Chạy trong `bwrap` với HOME riêng (ro-bind binary `muop-agent-server`):

```bash
codex mcp add muop-agent --env PORT=8787 -- /home/john/Documents/muop-ecosystem/muop-agent/server/target/release/muop-agent-server mcp
codex mcp list --json
```

Đầu ra:

- `mcp add`: `rc=0`, `Added global MCP server 'muop-agent'.`
- `mcp list --json`: `rc=0`, JSON gồm `name: "muop-agent"`, `enabled: true`, `transport: {type: "stdio", command: ".../muop-agent-server", args: ["mcp"], env: {"PORT": "8787"}, env_vars: [], cwd: null}`.
- File sinh ra `$HOME/.codex/config.toml`:

```toml
[mcp_servers.muop-agent]
command = "/home/john/Documents/muop-ecosystem/muop-agent/server/target/release/muop-agent-server"
args = ["mcp"]

[mcp_servers.muop-agent.env]
PORT = "8787"
```

- Khi khởi động `codex app-server` trong cùng HOME riêng:
  - `config/read` thấy đầy đủ `config.mcp_servers["muop-agent"]` với `env: {"PORT": "8787"}` và `enabled: true`.
  - `mcpServerStatus/list` **khởi chạy được MCP server trong bwrap** và trả `serverInfo: {"name":"muop-agent","version":"1.1.22"}` cùng danh sách tool (`desk_apps`, ...).

### Đối chiếu với `server/src/mcp/install.rs`

`ensure_codex_registration()` (dòng 138–168) hiện tại:
- Gọi `codex mcp list --json` / `remove` / `add muop-agent -- <exe> mcp` trực tiếp trên HOME của daemon.
- **Không** truyền `--env PORT=<port>`. Trong sandbox, `build_env` xóa `PORT` của host nên MCP con không biết cổng server nếu cổng ≠ `8787`.
- Hàm `codex_list_matches` (dòng 121–135) kiểm `name`, `enabled`, `transport.command`, `transport.args == ["mcp"]` — **tương thích** với cấu trúc JSON của 0.179.0.
- Với tài khoản sandbox, nên ghi thẳng mục `[mcp_servers.muop-agent]` + `[mcp_servers.muop-agent.env] PORT = "<port>"` vào `<profile>/home/.codex/config.toml` (giống cách seed `mcp_config.json` của agy ở mục 7 của 8.31), không cần spawn `codex mcp add` (cũng tránh ghi nhầm `~/.codex` thật).

---

## 6. Cây tiến trình, `argv`, env trên host & dọn bằng `process_group(0)` + `killpg` — **ĐÃ KIỂM CHỨNG**

### 6.1. Cây tiến trình quan sát từ `/proc` trên host

```text
pid=1915499 ppid=1915484 pgid=1915499  /usr/bin/bwrap --unshare-pid --unshare-ipc --unshare-uts ... -- <CODEX_REAL> app-server
  pid=1915501 ppid=1915499 pgid=1915499  /usr/bin/bwrap ... (PID 1 bên trong PID namespace)
    pid=1915503 ppid=1915501 pgid=1915499  <CODEX_REAL> app-server
      pid=1915583 ppid=1915503 pgid=1915499  (ngắn hạn, đã thoát lúc đọc environ)
      pid=1915682 ppid=1915503 pgid=1915682  /bin/bash -lc ... (shell snapshot)   <-- KHÁC pgid!
      pid=1915712 ppid=1915503 pgid=1915712  /bin/bash -lc ... (shell snapshot)   <-- KHÁC pgid!
```

`env` đọc từ `/proc/<pid>/environ` trên host (cùng uid) thấy đầy đủ `HOME`, `XDG_*`, `MUOP_CODEX_HOST=1` ở outer bwrap, inner bwrap, `codex app-server` và cả các tiến trình bash con.

### 6.2. Phát hiện nghiêm trọng khi dọn tiến trình bằng `killpg(SIGTERM)`

`server/src/codex/process.rs::Session::kill()` (dòng 182–190) hiện chỉ gửi **`libc::killpg(pgid, libc::SIGTERM)`** (không `--die-with-parent`, không escalate `SIGKILL`).

| Kịch bản | Kết quả sau dọn |
| :--- | :--- |
| `codex app-server` (không `--die-with-parent`), `killpg(outer_pid, SIGTERM)` khi bash snapshot đã xong | `descendants after killpg: []` (sạch vì `codex` tự thoát trên SIGTERM và inner bwrap thoát theo) |
| Bất kỳ tiến trình cháu nào gọi `setsid()` (mô phỏng bằng `python3 -c 'os.setsid(); time.sleep(60)'`, không `--die-with-parent`), `killpg(outer_pid, SIGTERM)` | **SÓT 2 TIẾN TRÌNH**: `inner bwrap` (PID 1 của namespace **bỏ qua `SIGTERM`** vì không cài handler) **và** tiến trình cháu `setsid` (`pgid` khác) vẫn sống! *(đã tự dọn sạch ngay sau phép thử)* |
| Cùng kịch bản trên, `killpg(outer_pid, SIGKILL)` | **`after SIGKILL remaining: ''`** — kernel giết inner bwrap PID 1 và dọn sạch cả cây trong PID namespace (kể cả hậu duệ `setsid` khác `pgid`) |
| Cùng kịch bản trên với `--die-with-parent` + `SIGTERM` vào outer bwrap | **`after SIGTERM (dwp=True) remaining: ''`** — sạch ngay lập tức |

> **Phát hiện quan trọng**: với `codex app-server` chạy trong `bwrap`, `killpg(SIGTERM)` đơn lẻ **không bảo đảm** dọn sạch nếu có tiến trình con tách session/pgid (như `bash` snapshot `pgid=1915682` vừa quan sát!). Để `Session::kill()` không rò tiến trình: gửi `SIGTERM` trước, đợi ngắn (vd 1–2s) rồi escalate `SIGKILL` qua `killpg(pgid, SIGKILL)` — **hoặc** bật `--die-with-parent` nếu không cần `app-server` sống qua restart server (D7 và `8.21` ghi lượt Codex không được nhận lại sau restart, nên `--die-with-parent` rất hợp lý cho `codex app-server`!).

---

## 7. Nhiều `app-server` song song (hai HOME riêng khác nhau) — **ĐÃ KIỂM CHỨNG**

Chạy đồng thời 2 `codex app-server` (A: `ha`, B: `hb`) trong 2 `bwrap` riêng:

| Phép thử | Kết quả |
| :--- | :--- |
| `initialize` song song | Cả A và B thành công (`ok=True`, `ok=True`) |
| `account/read` song song | Cả A và B thành công, độc lập |
| `model/list` song song | Cả A và B trả 12 model |
| SQLite / file lock (`state_5.sqlite`, `logs_2.sqlite`, `.tmp/*.lock`) | **Không xung đột** vì nằm trong 2 thư mục HOME riêng |
| **`account/login/start {type: "chatgpt"}` song song** | **XUNG ĐỘT NGẦM TRÊN CỔNG `127.0.0.1:1455`!** |

Bằng chứng xung đột cổng `1455`:

```text
A login: a6399676-f6d8-4ea7-9e21-991f15ce937e  -> ss: LISTEN 127.0.0.1:1455 users:(("codex",pid=A))
B login: ...                                   -> ss: LISTEN 127.0.0.1:1455 users:(("codex",pid=B))   # B cướp cổng 1455!
A events: [{"method":"account/login/completed","params":{"loginId":"a6399676-...","success":false,"error":"Login server error: Login cancelled"}}]
cancel A: {"result":{"status":"notFound"}}
cancel B: {"result":{"status":"canceled"}}
ss after canceling both: (none)
```

Cả **tài khoản Main + Sandbox** lẫn **2 Sandbox** đều dùng chung cổng cố định `127.0.0.1:1455` (vì không `--unshare-net`). Khi B gọi `account/login/start`, B **tự hủy ngầm** phiên đăng nhập đang chờ của A rồi chiếm cổng `1455`.

---

## 8. Tổng hợp ĐÃ KIỂM CHỨNG / CHƯA KIỂM CHỨNG

### ĐÃ KIỂM CHỨNG
- [x] Symlink `~/.local/bin/codex -> ~/.codex/packages/standalone/current/bin/codex` bị treo nếu chỉ bind theo `path_ro_binds`; `canonicalize` + `--ro-bind` trực tiếp binary thật chạy tốt.
- [x] Handshake `initialize` + `initialized`, `account/read` trả `account: null`, `model/list` trả 12 model dù chưa đăng nhập, `account/rateLimits/read` trả `-32600`.
- [x] Danh sách file tạo trong `$HOME/.codex` (SQLite, `skills/.system`, `installation_id`, `config.toml`, `.tmp/*.lock`), `cli_auth_credentials_store = "file"`, hành vi `CODEX_HOME` và `OPENAI_API_KEY` giả.
- [x] `account/login/start {type: "chatgpt"}` dùng cổng cố định `127.0.0.1:1455`, host tới được (`HTTP 400 State mismatch`), `account/login/cancel` đóng cổng sạch sẽ.
- [x] Sandbox lồng thất bại hoàn toàn trong `bwrap` do AppArmor `unpriv_bwrap` (`CAP_SYS_ADMIN` denied), kể cả `--enable use_legacy_landlock` (panic); chỉ `danger-full-access` và `externalSandbox` chạy được.
- [x] `codex mcp add/list --json` ghi `[mcp_servers.muop-agent]` + `.env.PORT`, `app-server` nạp và chạy được `muop-agent-server mcp` qua `mcpServerStatus/list`.
- [x] Cây tiến trình, env marker trên `/proc/<pid>/environ`; phát hiện `killpg(SIGTERM)` sót inner bwrap + cháu `setsid`, còn `killpg(SIGKILL)` và `--die-with-parent` dọn sạch.
- [x] Hai `app-server` song song không xung đột file/SQLite/RPC, nhưng **xung đột cướp cổng `1455`** khi đăng nhập OAuth đồng thời.
- [x] Thư mục tạm `/tmp/codex-s2-*`, `/tmp/codex-schema-*` đã dọn; không có tiến trình spike sót; daemon `1877678` còn nguyên; `git status` sạch ngoài file báo cáo này.

### CHƯA KIỂM CHỨNG
- [ ] Đăng nhập OAuth ChatGPT thật end-to-end trong sandbox và vị trí/quyền chính xác của `auth.json` sau login (cần người dùng thao tác, D9).
- [ ] `account/login/start {type: "chatgptDeviceCode"}` (giải pháp thay thế nếu không muốn khóa cổng `1455`).
- [ ] Lượt chat thật (`thread/start` + `turn/start` non-ephemeral), rollout `$CODEX_HOME/sessions/YYYY/MM/DD/rollout-*.jsonl`, `account/rateLimits/read` sau khi đăng nhập.
- [ ] Hành vi hỏi quyền thực tế (`item/commandExecution/requestApproval`, `item/fileChange/requestApproval`) khi dùng `approvalPolicy: "on-request"` (so với `"untrusted"`) + `approvalsReviewer: "user"` kèm `sandbox: "danger-full-access"` / `sandboxPolicy: {"type": "externalSandbox", "networkAccess": "enabled"}`.
- [ ] `turn/start` với `externalSandbox` và khả năng Codex gọi tool của MCP `muop-agent` trong một lượt chat thật.
- [ ] Hành vi trên máy Linux không có AppArmor `unpriv_bwrap`.

---

## 9. KHUYẾN NGHỊ CHO WORKER N1 / XC1 / XC2 / XC3

### Worker N1 (`cli_sandbox` + bwrap tổng quát + DB)
1. **Binary bind**: bổ sung trường/helper bind binary đã `canonicalize` (như `spec.agy_bin`), **không** dựa vào `path_ro_binds` để giữ `~/.local/bin/codex` vì symlink trung gian `~/.codex/packages/standalone/current` bị HOME riêng che.
2. **Env**: giữ nguyên `env_clear()` + whitelist; **không** chuyển tiếp `OPENAI_*`, `CODEX_*`, `DBUS_SESSION_BUS_ADDRESS`. Thêm marker env riêng (vd `MUOP_CODEX_HOST=1`) qua `Command::env` để dễ nhận diện/dọn tiến trình.
3. **`--die-with-parent`**: bật `die_with_parent: true` cho `codex app-server` của sandbox (Codex không nhận lại lượt sau restart nên không cần sống qua restart như agy hub, và nó khắc phục luôn lỗi inner bwrap bỏ qua `SIGTERM`).
4. **Không `--unshare-net`**, giữ `--unshare-pid --unshare-ipc --unshare-uts` (callback OAuth `127.0.0.1:1455` và kết nối MCP/server `127.0.0.1:8787` cần mạng dùng chung).
5. **Đường dẫn profile**: `<app_data>/codex-sandboxes/<id>/home` (tuyệt đối không đặt dưới `/tmp`, để tránh cảnh báo `Cannot create Codex helper binaries`). `chmod 0700`.
6. **Không cần keyring/D-Bus**: `cli_auth_credentials_store` mặc định đã là `"file"`; đặt `use_keyring: false` cho profile Codex.

### Worker XC1 (`codex/` registry client + process lifecycle)
1. **Spawn `bwrap` bằng `<CODEX_REAL>`** (đã `canonicalize(codex::bin()?)`).
2. **Dọn tiến trình chắc chắn**: sửa `Session::kill()` (`server/src/codex/process.rs:182-190`) để gửi `SIGTERM` rồi escalate `SIGKILL` (vd sau 1.5–2s nếu nhóm còn sống) đối với sandbox `bwrap`, **vì PID 1 của PID namespace (inner bwrap) bỏ qua `SIGTERM`** khi có cháu `setsid()`. Bật thêm `--die-with-parent` ở N1 làm lớp bảo vệ thứ hai.
3. **Seed `config.toml`**: khi tạo profile Codex, gieo `<profile>/home/.codex/config.toml` có `[mcp_servers.muop-agent]` trỏ `<current_exe> mcp` kèm `[mcp_servers.muop-agent.env] PORT = "<listen_port>"` (không gọi `codex mcp add` vì sợ lệch HOME; không copy credential từ `~/.codex` thật).
4. **Cân nhắc log warning**: `configWarning` ("Codex's Linux sandbox uses bubblewrap...") là bình thường khi chạy trong `bwrap`, không coi là lỗi fatal.

### Worker XC2 (`codex_auth/` + `api/codex.rs` theo tài khoản)
1. **Khóa tuần tự đăng nhập OAuth cổng `1455` (BẮT BUỘC)**: vì `account/login/start {type: "chatgpt"}` luôn chiếm cổng cố định `127.0.0.1:1455` và **tự hủy ngầm** phiên đang chờ của tài khoản khác (kể cả Main ↔ Sandbox). Đặt mutex/trạng thái toàn cục `active_login_account`:
   - Nếu đang có tài khoản khác chờ đăng nhập, trả lỗi tiếng Việt rõ ràng (vd `"Đang chờ đăng nhập tài khoản <nhãn>, hãy hoàn tất hoặc hủy trước"`) thay vì gửi `account/login/start` làm đứt phiên kia.
   - Đánh dấu **phương án dự phòng**: kiểm tra `type: "chatgptDeviceCode"` ở bước kiểm thử live nếu muốn đăng nhập song song không cần cổng `1455`.
2. **Xác định trạng thái đăng nhập**: chỉ dựa vào `account/read` (`account != null`), **không** suy từ `model/list` (vì `model/list` vẫn trả 12 model khi chưa login).
3. **`account/login/completed`**: vẫn kiểm `loginId` theo từng tài khoản (mỗi tài khoản một `CodexClient` riêng nên đã tách stream sự kiện).

### Worker XC3 (`chat/codex_session.rs`, `scanner/codex_rollout.rs`, quyền)
1. **Sandbox lồng**: với `CodexClient` của tài khoản sandbox, **không** gửi `sandbox: "workspace-write"` hay `sandboxPolicy.type: "workspaceWrite"` (sẽ lỗi `bwrap: No permissions to create a new namespace` ở mọi lệnh thực thi, kể cả `use_legacy_landlock`).
   - `thread/start` / `thread/resume`: dùng `sandbox: "danger-full-access"`.
   - `turn/start`: ưu tiên thử `sandboxPolicy: {"type": "externalSandbox", "networkAccess": "enabled"}` (đã xác nhận `command/exec` chạy OK trong `bwrap`, ngoài bind vẫn bị `--ro-bind / /` chặn ghi); fallback `"dangerFullAccess"` nếu lượt chat thật có vấn đề.
2. **Giữ hành vi hỏi quyền**: chế độ `ask` giữ `approvalPolicy: "on-request"` và đặt tường minh `approvalsReviewer: "user"`. **Bắt buộc** có case kiểm thử live (sau D9) kiểm chứng: (a) ghi file ngoài cwd trong chế độ `ask` có bật `requestApproval` không; (b) nếu `on-request` không hỏi đủ chặt khi tắt sandbox lồng, cân nhắc đổi riêng cho sandbox sang `approvalPolicy: "untrusted"` (có trong schema 0.179.0).
3. **Không ghi đè `config.toml` dùng chung** (`codex_permission_write` chỉ nên ghi cho `shared()` của Main, hoặc nếu ghi vào sandbox thì không ghi `sandbox_mode = "danger-full-access"` làm thay đổi hiểu nhầm trạng thái `ask` trên UI).
4. **Rủi ro còn lại**:
   - Đọc rộng do `--ro-bind / /` (cùng giới hạn mục 9.1 của `8.31-agy-sandbox-bwrap.md`).
   - Thư mục mountpoint rỗng `.codex/packages/standalone/releases/.../bin/codex` trong HOME riêng (không phải dữ liệu tài khoản).
   - Phiên bản `codex` nâng cấp sẽ đổi đường dẫn `releases/<version>-.../bin/codex`: cần `canonicalize` lại mỗi lần dựng `app-server` (nếu binary đổi khi đang chạy, restart client sandbox đó).
