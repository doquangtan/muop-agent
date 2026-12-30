# P3 — Kiểm chứng mở rộng script đối chiếu sandbox (Task V1)

- **Thời điểm:** 2026-12-29
- **Phạm vi sửa:**
  - `server/scripts/test_cli_sandbox_parity.py`
  - `server/scripts/test_agy_sandbox_parity.py`
  - `docs/test-reports/cli-sandbox/P3-verify.md`
- **Không thực hiện:** Không sửa mã nguồn sản xuất (`server/src/`), không restart daemon, không gửi lượt chat thật (`--live-chat`), không `git checkout`/`restore`/`stash`, không kill tiến trình đang chạy.

> Lưu ý bảo mật: Cả hai script chỉ dùng thư viện chuẩn Python, không in giá trị biến môi trường nhạy cảm/token/email/credential URL, mã thoát `0` (không có `FAIL`), `1` (có `FAIL` hoặc server không phản hồi), `2` (sai tham số qua `SafeArgumentParser`).

---

## 1. Mở rộng mục 5 ở cả hai script

Cả hai script giữ nguyên cơ chế tìm tiến trình `bwrap` của tài khoản qua `/proc/<pid>/cmdline` + `/proc/<pid>/environ`, giữ nguyên các cờ an toàn trong `argv` (đã cập nhật đầy đủ arity theo `bwrap --help`), thay phần sau `--` bằng `/bin/sh -c` và chạy kiểm tra công cụ thật.

| Hạng mục | ID trong script | Mô tả kiểm tra | PASS / FAIL / SKIP |
| --- | :---: | --- | --- |
| (a) Công cụ thật | `5a` | `command -v` + phiên bản (`go version`; `--version` cho 7 công cụ còn lại) với `flutter`, `dart`, `cargo`, `node`, `npm`, `go`, `git`, `gh` so với `PATH` thực của daemon (qua chuỗi cha `PPid` hoặc `exe` `muop-agent-server` trên cổng `8787`, kèm các thư mục toolchain chuẩn dưới `host_home`) | `PASS`: đủ và thoát 0; `FAIL`: thiếu hoặc lỗi version; `SKIP`: host và toolchain chuẩn không có công cụ nào |
| (f) Chia sẻ SSH/Git | `5b` | Đối chiếu tồn tại `~/.ssh`, `~/.git-credentials` (và `~/.config/git` ở agy) theo cờ `shareSsh`, `shareGit` (đã có; agy được sửa để dùng `host_home` tách từ `--bind` thay vì `~` tiến trình chạy script) | `PASS`/`FAIL`/`SKIP` (khi API thiếu cờ) |
| Uploads | `5c` | Kiểm tra `--ro-bind-try` thư mục `uploads` đọc được trong sandbox (giữ nguyên) | `PASS`/`FAIL`/`SKIP` (khi host chưa có `uploads`) |
| Cô lập HOME (CLI) | `5d` | Chỉ trong `test_cli_sandbox_parity.py`: đối chiếu `dev:ino` của `.`, `.claude`, `.codex` giữa profile và Main (giữ nguyên) | `PASS`/`FAIL` |
| (b) Quyền ghi cache & project tạm | `5e` | Ghi file tạm tên duy nhất (`.parity_wt_<uuid>`, kiểm `! -e` trước khi ghi) rồi xóa ngay và xác nhận đã xóa trong `$HOME/.pub-cache`, `$HOME/.cargo/registry`, `$HOME/flutter/bin/cache` (chỉ kiểm thư mục tồn tại trên host) và thư mục project tạm gắn `--bind` (dọn bằng `TemporaryDirectory`) | `PASS`: mọi mục đã kiểm đều ghi/xóa OK (ghi chú thư mục vắng trên host); `FAIL`: bất kỳ mục nào lỗi; `SKIP`: không có thư mục nào để kiểm |
| (c) Build/test Cargo | `5f` | `cargo new --vcs none --quiet` + `cargo test --offline --quiet` trong `mktemp -d /tmp/parity-cargo-XXXXXX` (dọn bằng `trap EXIT`) | `PASS`: thoát 0 cả hai; `FAIL`: lỗi; `SKIP`: `cargo` không có trong sandbox |
| (d) Chặn ghi `/usr` | `5g` | Thử tạo `/usr/.parity_ro_<uuid>` (chỉ khi `id -u != 0`); nếu ghi được thì xóa ngay và báo lỗi | `PASS`: bị chặn; `FAIL`: ghi được; `SKIP`: chạy bằng uid 0 |
| (e) Env toolchain & lọc bí mật | `5h` | Đọc `TOOLCHAIN_ENV_VARS` (`PUB_CACHE`, `FLUTTER_ROOT`, `CARGO_HOME`, `RUSTUP_HOME`, `GOPATH`, `GOROOT`, `NVM_DIR`, `NVM_BIN`, `ANDROID_HOME`, `ANDROID_SDK_ROOT`, `JAVA_HOME`, `GRADLE_USER_HOME`, `XDG_CACHE_HOME`, `XDG_CONFIG_HOME`) từ daemon/host env; quét TÊN mọi biến từ `/proc/<pid>/environ`, `--setenv` trong `argv` và `ENVKEY` bên trong probe tìm `TOKEN`/`KEY`/`SECRET` (chỉ in TÊN biến, không bao giờ in giá trị). Ngoại lệ duy nhất theo thiết kế agy hub (`server/src/agy_sandbox/bwrap.rs:1038`): `ANTIGRAVITY_SERVER_CSRF_TOKEN` chỉ được phép trong `environ` của tiến trình `--hub` (nếu xuất hiện ở `--setenv` trên `argv` hoặc tiến trình không phải hub vẫn `FAIL`). Claude/Codex không có ngoại lệ nào. | `PASS`: đủ biến toolchain host có và không lộ bí mật; `FAIL`: lộ biến bí mật hoặc thiếu biến toolchain; `SKIP`: daemon/host không đặt biến toolchain và không lộ bí mật |

Thay đổi bảo vệ bổ sung trong `server/scripts/test_agy_sandbox_parity.py`: thêm `SafeArgumentParser` và kiểm định URL `--server` (chặn user/pass/query/fragment, thoát mã `2` không lặp lại credential).

---

## 2. ĐÃ KIỂM CHỨNG

### 2.1. Cú pháp và trợ giúp CLI

| Lệnh | Kết quả |
| --- | --- |
| `python3 -I -m py_compile server/scripts/test_cli_sandbox_parity.py server/scripts/test_agy_sandbox_parity.py` | PASS (mã 0) |
| `python3 -I server/scripts/test_cli_sandbox_parity.py --help` | PASS (mã 0) |
| `python3 -I server/scripts/test_agy_sandbox_parity.py --help` | PASS (mã 0) |

### 2.2. Ma trận server giả + bwrap giả (Claude, Codex, agy)

Harness tạm đặt ngoài kho tại `/home/john/.gemini/antigravity/brain/2721135e-88ca-4a85-9808-71ebd8639cf1/scratch/verify_parity_matrix.py`. Mỗi kịch bản tạo thư mục tạm riêng, `host_home` riêng, `profile_home` riêng, tài khoản `sb-<12 hex>` riêng, xóa symlink cũ trước khi tạo symlink mới, chạy server HTTP giả trên cổng ngẫu nhiên (`127.0.0.1:0`), chạy tiến trình `bwrap` giả tự thoát khi xóa file sentinel (không dùng `kill`), và shim `bwrap` qua `exec -a <shim_path>` để không đụng `/usr/bin/bwrap` thật.

Lệnh:
```bash
python3 -I /home/john/.gemini/antigravity/brain/2721135e-88ca-4a85-9808-71ebd8639cf1/scratch/verify_parity_matrix.py
```

Kết quả: **PASS (mã 0) — `45 matrix scenarios + 4 bad-arg checks, 0 failures`**, không rò rỉ email giả, token giả, API key giả, CSRF giả hay mật khẩu URL giả trong `stdout`/`stderr`.

| Kịch bản | Mã thoát | Claude | Codex | agy | Nhánh đã kiểm |
| --- | :---: | :---: | :---: | :---: | --- |
| `no_bwrap_skip` | 0 | PASS | PASS | PASS | `5a, 5b, 5c, 5e, 5f, 5g, 5h` = `SKIP` |
| `full_pass` | 0 | PASS | PASS | PASS | `5a, 5b, 5c, 5e, 5f, 5g, 5h` = `PASS` (gồm `go version`, 3 cache + project tạm, `cargo new` + `cargo test`, `/usr` chặn, `PUB_CACHE` + `CARGO_HOME`) |
| `fail_tool_missing` | 1 | PASS | PASS | PASS | `5a` = `FAIL` (`npm` thiếu); các mục khác `PASS` |
| `fail_tool_ver_fail` | 1 | PASS | PASS | PASS | `5a` = `FAIL` (`flutter --version` lỗi); các mục khác `PASS` |
| `skip_no_tools_no_env` | 0 | PASS | PASS | PASS | `5a` = `SKIP`, `5f` = `SKIP`, `5h` = `SKIP`, `5e` = `PASS` (3 cache vắng trên host, `project_tmp` ghi/xóa OK) |
| `fail_cache_ro` | 1 | PASS | PASS | PASS | `5e` = `FAIL` (`pub_cache`, `flutter_cache` chỉ đọc) |
| `fail_cargo_test` | 1 | PASS | PASS | PASS | `5f` = `FAIL` |
| `fail_usr_writable` | 1 | PASS | PASS | PASS | `5g` = `FAIL` |
| `skip_usr_root` | 0 | PASS | PASS | PASS | `5g` = `SKIP` |
| `fail_missing_toolchain_env` | 1 | PASS | PASS | PASS | `5h` = `FAIL` (thiếu `PUB_CACHE`) |
| `fail_secret_in_environ` | 1 | PASS | PASS | PASS | `5h` = `FAIL` (`GITHUB_TOKEN` trong `environ`, giá trị không in) |
| `fail_secret_in_setenv` | 1 | PASS | PASS | PASS | `5h` = `FAIL` (`OPENAI_API_KEY` trong `--setenv`, giá trị không in) |
| `fail_share_git` | 1 | PASS | PASS | PASS | `5b` = `FAIL` |
| `skip_share_flags` | 1 | PASS | PASS | PASS | `5b` = `SKIP` (mục 1 `FAIL` vì thiếu `shareGit`/`shareSsh`) |
| `hub_csrf_allowed` (agy) | 0 | — | — | PASS | `5h` = `PASS` (ngoại lệ hub `ANTIGRAVITY_SERVER_CSRF_TOKEN` trong `environ`, giá trị không in) |
| `hub_csrf_argv_fail` (agy) | 1 | — | — | PASS | `5h` = `FAIL` (`ANTIGRAVITY_SERVER_CSRF_TOKEN` trên `argv --setenv`) |
| `nonhub_csrf_fail` (agy) | 1 | — | — | PASS | `5h` = `FAIL` (`ANTIGRAVITY_SERVER_CSRF_TOKEN` trong tiến trình không phải hub) |

Kiểm tra sai tham số:

| Trường hợp | Mã thoát | Rò rỉ credential | Kết quả |
| --- | :---: | :---: | --- |
| `cli-claude-bad-account` (`--account sb-XYZ`) | 2 | Không | PASS |
| `cli-codex-cred-url` (`--server http://user:<fake>@127.0.0.1:9`) | 2 | Không | PASS |
| `agy-bad-account` (`--account sb-XYZ`) | 2 | Không | PASS |
| `agy-cred-url` (`--server http://user:<fake>@127.0.0.1:9`) | 2 | Không | PASS |

### 2.3. Kiểm tra Rust (`server/`)

Chạy với `PATH="$HOME/.cargo/bin:$PATH"`.

| Lệnh | Kết quả | Chi tiết |
| --- | --- | --- |
| `cd server && cargo fmt --check` | PASS (mã 0) | Không có sai lệch định dạng |
| `cd server && cargo check --tests` | PASS (mã 0) | 45 cảnh báo sẵn có |
| `cd server && cargo test --bin muop-agent-server -- --test-threads=1 agy_sandbox cli_sandbox` | **FAIL (mã 101)** | `124 passed; 1 failed; 0 ignored; 1340 filtered out; finished in 1.02s` |
| `cd server && cargo test --bin muop-agent-server -- --exact agy_sandbox::keyring::tests::alive_requires_matching_name_and_starttime --nocapture` | PASS (mã 0) | `1 passed; 0 failed; finished in 0.00s` (pass khi chạy riêng) |

Chi tiết ca lỗi duy nhất trong lần chạy nhóm:
- Test: `agy_sandbox::keyring::tests::alive_requires_matching_name_and_starttime`
- Vị trí: `server/src/agy_sandbox/keyring.rs:892:9` (`assertion failed: imp::alive(good, "sleep")`)
- Trạng thái file: `server/src/agy_sandbox/keyring.rs` không nằm trong các file đã sửa hiện tại của working tree.
- Phân loại: Lỗi chập chờn (flaky) — chạy riêng `--exact` đạt ngay trong `0.00s`. Chưa xác định chắc chắn nguyên nhân gốc; nghi có cuộc đua thời gian đọc `/proc/<pid>/cmdline` hoặc `comm` ngay sau khi spawn `sleep` (trên Ubuntu hiện tại `/usr/bin/sleep -> ../lib/cargo/bin/coreutils/sleep`, khi thử tay `cat /proc/$sp/comm` trả về `sleep`).

---

## 3. CHƯA KIỂM CHỨNG

- **Chạy hai script trên sandbox thật của daemon mới (Task V2):** Chưa chạy. Do không restart daemon trong Task V1, phần kiểm tra thực tế trên `bwrap` thật của agy/Claude/Codex (gồm đối chiếu `PATH` thật của daemon, quyền ghi thật vào `.pub-cache`/`.cargo/registry`/`flutter/bin/cache`, `cargo new` + `cargo test` thật trong `/tmp`, chặn ghi `/usr` thật trong namespace bwrap và kiểm env thật) do PM thực hiện ở V2 sau khi build/restart daemon.
- **Lượt chat thật (`--live-chat`):** Không chạy (tránh tốn quota và tạo conversation).
- **Lệnh build/test ngoài phạm vi:** Chưa chạy toàn bộ `cargo test` (1.465 test) và chưa chạy `flutter analyze`/`flutter test` vì Task V1 chỉ yêu cầu `cargo fmt --check`, `cargo check --tests` và test `agy_sandbox`/`cli_sandbox`.
- **Trạng thái `git diff` hiện tại của `server/src/`:** Working tree đang có sẵn thay đổi từ các worker trước (`bwrap.rs`, `api/agy_sandbox.rs`, `api/cli_sandbox.rs`, `seed_claude.rs`, `seed_codex.rs`, `wrap.rs`, `infra/tools.rs`). Task V1 không chạm tới các file đó.
- **Nhánh `5g` khi chạy thực tế bằng uid 0:** Chỉ kiểm qua output mô phỏng từ shim (`force_usr_ro="skip_root"`), chưa chạy bằng root thật.

---

## 4. Khuyến nghị

1. **V2 (PM, sau khi restart daemon):** Chạy lần lượt trên sandbox thật (không `--live-chat`):
   - `python3 -I server/scripts/test_agy_sandbox_parity.py --account <sb-id>`
   - `python3 -I server/scripts/test_cli_sandbox_parity.py --provider claude --account <sb-id>`
   - `python3 -I server/scripts/test_cli_sandbox_parity.py --provider codex --account <sb-id>`
2. **Xử lý flaky `alive_requires_matching_name_and_starttime` (`server/src/agy_sandbox/keyring.rs:885-892`, worker Rust):** Kiểm tra race sau `Command::new("sleep").spawn()` khi đọc `/proc/<pid>/cmdline` và `/proc/<pid>/stat` (hoặc đợi ngắn cho tới khi `comm`/`cmdline` phản ánh `sleep` trước khi khẳng định `imp::alive`). Chạy lại: `cd server && cargo test --bin muop-agent-server -- --test-threads=1 agy_sandbox cli_sandbox`.
