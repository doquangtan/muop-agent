# P4 — Đo lại công cụ TRONG sandbox Pi sau sửa lỗi

- **Thời điểm đo:** 2026-12-29 (~12:00–12:01 +07:00)
- **Thư mục project:** `/home/john/Documents/muop-ecosystem/muop-agent`
- **Tài khoản sandbox:** `Pi`
- **Đối chiếu gốc:** [P1-tools-in-sandbox.md](P1-tools-in-sandbox.md) (đo lúc 11:33–11:35 +07:00)
- **Phạm vi:** Chỉ đo và ghi báo cáo vào đúng file này; không sửa mã nguồn, không kill tiến trình, không format thư mục rộng, không thao tác `git checkout/restore/stash`, không restart daemon. Đã dọn mọi file tạm (`/tmp/p4crate` đã xóa và xác minh không còn; mọi file `.p4_write_test_1798520439_217` tạo thành công đều đã xóa ngay sau `touch`).

> Lưu ý bảo mật: không in giá trị của biến môi trường nhạy cảm (chỉ in `SET`/`UNSET`, tên biến, và `PATH`). Không in nội dung bất kỳ file credential nào.

---

## 1. Bảng so sánh trước / sau (P1 vs P4)

### Nhóm 1 — Flutter & Dart (trong thư mục project)

| Mục | P1 (trước) | P4 (sau) | Trạng thái đo | Ghi chú P4 |
| :--- | :--- | :--- | :--- | :--- |
| `flutter --version` | FAIL (`RC=1`, `flutter/bin/cache` `ro`) | **PASS (`RC=0`)** | ĐÃ đo | `Flutter 3.50.1`, `Tools • Dart 3.14.0 • DevTools 2.61.0` |
| `dart --version` | FAIL (`RC=1`, `flutter/bin/cache` `ro`) | **PASS (`RC=0`)** | ĐÃ đo | `Dart SDK version: 3.14.0 (stable) (Wed Nov 4 16:28:39 2026 -0800) on "linux_x64"` |
| `flutter analyze` | FAIL (`RC=1`, `flutter/bin/cache` `ro`) | **PASS (`RC=0`)** | ĐÃ đo | `No issues found! (ran in 10.0s)` |
| `flutter test test/agy_account_picker_wiring_test.dart` | FAIL (`RC=1`, `flutter/bin/cache` `ro`) | **PASS (`RC=0`)** | ĐÃ đo | `+7: All tests passed!` |

### Nhóm 2 — Node / npm / npx

| Mục | P1 (trước) | P4 (sau) | Trạng thái đo | Ghi chú P4 |
| :--- | :--- | :--- | :--- | :--- |
| `node --version` | FAIL (`MISSING` / `RC=127`) | **PASS (`RC=0`)** | ĐÃ đo | `/home/john/.nvm/versions/node/v22.21.1/bin/node` → `v22.21.1` |
| `npm --version` | FAIL (`MISSING` / `RC=127`) | **PASS (`RC=0`)** | ĐÃ đo | `/home/john/.nvm/versions/node/v22.21.1/bin/npm` → `11.19.1` |
| `npx --version` | FAIL (`MISSING` / `RC=127`) | **PASS (`RC=0`)** | ĐÃ đo | `/home/john/.nvm/versions/node/v22.21.1/bin/npx` → `11.19.1` |

### Nhóm 3 — Cargo / Go / Git

| Mục | P1 (trước) | P4 (sau) | Trạng thái đo | Ghi chú P4 |
| :--- | :--- | :--- | :--- | :--- |
| `cd server && cargo check` | OK (`RC=0`, 64 warnings) | **OK (`RC=0`)** | ĐÃ đo | `Finished dev profile [unoptimized + debuginfo] target(s) in 16.67s`, 64 warnings |
| `cargo new /tmp/p4crate && cd /tmp/p4crate && cargo test` | OK (`RC=0`) | **OK (`RC=0`)** | ĐÃ đo | `test result: ok. 0 passed; 0 failed` (P1 dùng `/tmp/p1crate`); đã xóa `/tmp/p4crate` |
| `go version` | OK (`RC=0`) | **OK (`RC=0`)** | ĐÃ đo | `go version go1.26.8 linux/amd64` |
| `git status` | OK (`RC=0`, sạch) | **OK (`RC=0`)** | ĐÃ đo | `## main...origin/main`; có sẵn 11 file modified (bản sửa trước đó) và 3 file untracked (`P1`, `P2`, `P3`) |

### Nhóm 4 — Thử ghi (touch file tên duy nhất `.p4_write_test_1798520439_217` rồi xóa)

| Đường dẫn | P1 (trước) | P4 (sau) | Trạng thái đo | Chi tiết P4 |
| :--- | :--- | :--- | :--- | :--- |
| `~/.pub-cache` | FAIL (`RC=1`, `ro`) | **OK (`TOUCH_RC=0`, `RM_RC=0`)** | ĐÃ đo | Mount `rw` |
| `~/.cargo/registry` | FAIL (`RC=1`, `ro`) | **OK (`TOUCH_RC=0`, `RM_RC=0`)** | ĐÃ đo | `/home/john/.cargo` mount `rw` |
| `~/.cargo/git` | FAIL (`RC=1`, `ro`) | **OK (`TOUCH_RC=0`, `RM_RC=0`)** | ĐÃ đo | `/home/john/.cargo` mount `rw` |
| `~/.rustup` | FAIL (`RC=1`, `ro`) | **OK (`TOUCH_RC=0`, `RM_RC=0`)** | ĐÃ đo | Mount `rw` |
| `~/flutter/bin/cache` | FAIL (`RC=1`, `ro`) | **OK (`TOUCH_RC=0`, `RM_RC=0`)** | ĐÃ đo | `/home/john/flutter` mount `rw` |
| `~/.gradle` | FAIL (`RC=1`, `ro`) | **OK (`TOUCH_RC=0`, `RM_RC=0`)** | ĐÃ đo | Mount `rw` |
| `~/.nvm` | FAIL (`RC=1`, `ro`) | **OK (`TOUCH_RC=0`, `RM_RC=0`)** | ĐÃ đo | Mount `rw` |
| `~/go` | FAIL (`RC=1`, `ro`) | **OK (`TOUCH_RC=0`, `RM_RC=0`)** | ĐÃ đo | Mount `rw` |
| `/var/tmp` | FAIL (`RC=1`, `ro`) | **FAIL (`TOUCH_RC=1`, `ro`)** | ĐÃ đo | `touch: cannot touch '/var/tmp/.p4_write_test_1798520439_217': Read-only file system` (vẫn nằm dưới `--ro-bind / /`) |
| `/usr/local` | FAIL (`RC=1`, `ro`) | **FAIL (`TOUCH_RC=1`, `ro`)** | ĐÃ đo | `Read-only file system` — đúng kỳ vọng vẫn chỉ đọc |
| `$HOME` (`/home/john`) | OK | **OK (`TOUCH_RC=0`, `RM_RC=0`)** | ĐÃ đo | Profile `home_dir` mount `rw` |
| `/tmp` | OK | **OK (`TOUCH_RC=0`, `RM_RC=0`)** | ĐÃ đo | `tmpfs` `rw` |
| Thư mục project (`/home/john/Documents/muop-ecosystem/muop-agent`) | OK | **OK (`TOUCH_RC=0`, `RM_RC=0`)** | ĐÃ đo | `/home/john/Documents/muop-ecosystem` mount `rw` |

### Nhóm 5 — Biến môi trường (`SET`/`UNSET`, không in giá trị)

| Biến | P1 (trước) | P4 (sau) | Trạng thái đo |
| :--- | :--- | :--- | :--- |
| `PUB_CACHE` | `UNSET` | `UNSET` | ĐÃ đo |
| `FLUTTER_ROOT` | `UNSET` | `UNSET` | ĐÃ đo |
| `CARGO_HOME` | `UNSET` | `UNSET` | ĐÃ đo |
| `RUSTUP_HOME` | `UNSET` | `UNSET` | ĐÃ đo |
| `GOPATH` | `UNSET` | `UNSET` | ĐÃ đo |
| `GOROOT` | `UNSET` | `UNSET` | ĐÃ đo |
| `NVM_DIR` | `UNSET` | `UNSET` | ĐÃ đo |
| `ANDROID_HOME` | `UNSET` | `UNSET` | ĐÃ đo |
| `ANDROID_SDK_ROOT` | `UNSET` | `UNSET` | ĐÃ đo |
| `JAVA_HOME` | `UNSET` | `UNSET` | ĐÃ đo |
| `GRADLE_USER_HOME` | `UNSET` | `UNSET` | ĐÃ đo |
| `XDG_CACHE_HOME` *(tham chiếu thêm từ P1)* | `SET` | `SET` | ĐÃ đo |
| `XDG_CONFIG_HOME` *(tham chiếu thêm từ P1)* | `SET` | `SET` | ĐÃ đo |

- **Biến có tên chứa `TOKEN`, `KEY`, `SECRET`, hoặc `PASSWORD`:**
  - Chỉ có **`ANTIGRAVITY_CSRF_TOKEN`** — biến nội bộ của hub Antigravity (giống P1).
  - Không có biến credential/API key/secret/password nào khác trong môi trường.
- **`PATH` trong P4:**
  ```text
  /home/john/.gemini/antigravity/bin:/home/john/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/games:/usr/local/games:/snap/bin:/home/john/.lmstudio/bin:/home/john/flutter/bin:/home/john/.nvm/versions/node/v22.21.1/bin:/home/john/.cargo/bin:/home/john/Android/Sdk/platform-tools:/home/john/go/bin:/home/john/.pub-cache/bin
  ```
  So với P1: đã thêm `/home/john/.nvm/versions/node/v22.21.1/bin` và `/home/john/Android/Sdk/platform-tools`, đồng thời đưa `/home/john/flutter/bin` lên trước `.cargo/bin`.

- **Danh sách đầy đủ TÊN biến môi trường (không in giá trị):**
  `_`, `AGY_ENABLE_HUB`, `ANTIGRAVITY_AGENT`, `ANTIGRAVITY_AGENTAPI_EXE`, `ANTIGRAVITY_APP_DATA_DIR`, `ANTIGRAVITY_CONVERSATION_ID`, `ANTIGRAVITY_CSRF_TOKEN`, `ANTIGRAVITY_LS_ADDRESS`, `ANTIGRAVITY_LS_VERSION`, `ANTIGRAVITY_ROOT_CONVERSATION_ID`, `ANTIGRAVITY_SOURCE_METADATA`, `ANTIGRAVITY_TRAJECTORY_ID`, `DBUS_SESSION_BUS_ADDRESS`, `GIT_EDITOR`, `GIT_PAGER`, `HOME`, `LANG`, `MUOP_AGY_ACCOUNT`, `MUOP_AGY_HOST`, `PAGER`, `PATH`, `PWD`, `SHLVL`, `TERM`, `XDG_CACHE_HOME`, `XDG_CONFIG_HOME`, `XDG_DATA_HOME`.

### Nhóm 6 — Cách ly credential thật (chỉ kiểm tồn tại & nguồn gốc, không in nội dung)

| Đường dẫn trong sandbox | Tồn tại | Có phải của HOME thật? | Chi tiết |
| :--- | :--- | :--- | :--- |
| `~/.ssh` | **KHÔNG** | **KHÔNG** | Không tồn tại; không có trong `/proc/self/mountinfo` |
| `~/.git-credentials` | **KHÔNG** | **KHÔNG** | Không tồn tại; không có trong `/proc/self/mountinfo` |
| `~/.claude` | **KHÔNG** | **KHÔNG** | Không tồn tại; không có trong `/proc/self/mountinfo` |
| `~/.codex` | **CÓ** | **KHÔNG** | Chỉ có thư mục rỗng tạo sẵn từ lần mount cũ: `packages/standalone/releases/0.179.0-x86_64-unknown-linux-musl/bin/codex` (`0` byte, `-r--r--r--`, `Dec 28 23:21`). Không có file cấu hình/auth/credential nào và không có mountpoint `codex` trong `/proc/self/mountinfo` |

---

## 2. Kiểm tra bổ sung (đối chiếu P1)

- **Kiểm tra `command -v` một số công cụ khác của P1** *(chỉ kiểm tìm thấy trong `PATH`, CHƯA chạy `--version`)*:
  - Đã chuyển từ `MISSING` (P1) → `FOUND` (P4):
    - `yarn`: `/home/john/.nvm/versions/node/v22.21.1/bin/yarn`
    - `sqlite3`: `/home/john/Android/Sdk/platform-tools/sqlite3`
  - Vẫn `FOUND`: `rustc`, `rustup`, `go`, `java`, `adb`, `python3`, `git`, `make`, `curl`, `ssh`, `docker`, `bwrap`, `jq`
  - Vẫn `MISSING`: `pnpm`, `gradle`, `gh`, `rg`
- **Mount & quyền (`/proc/self/mountinfo`, `id`, `/proc/self/status`):**
  - Tổng điểm gắn `ro`: **67** (P1: **75**). Chênh lệch: 8 thư mục toolchain chuyển từ `ro` sang `rw` (`Android`, `.cargo`, `flutter`, `go`, `.gradle`, `.nvm`, `.pub-cache`, `.rustup`), bỏ bind `ro` của `.codex/.../bin/codex`, và thêm bind `ro` mới cho binary server đang chạy: `/home/john/Documents/muop-ecosystem/muop-agent/server/target/release/muop-agent-server`.
  - Các thư mục cache/config phụ nay gắn `rw`: `~/.android`, `~/.config/flutter`, `~/.dartServer`, `~/.dart-tool`, `~/.npm`.
  - `~/.gitconfig` vẫn gắn `ro`.
  - `id`: `uid=1000(john) gid=1000(john) groups=1000(john),65534(nogroup)x13`; `CapEff: 0000000000000000`; `NoNewPrivs: 1` (không đổi so với P1).

---

## 3. Hạng mục `CHƯA ĐO` (và lý do)

- `cargo fetch` / `cargo update` / tải crate mới: **CHƯA ĐO** (tránh sửa `Cargo.lock` hoặc tác động repo).
- `rustup update` / `rustup component add`: **CHƯA ĐO** (ngoài phạm vi đo).
- `flutter pub get`: **CHƯA ĐO** (ngoài phạm vi đề; đã xác nhận `~/.pub-cache` ghi được và `flutter analyze`/`flutter test` pass).
- `go mod download` / `go build` có module ngoài: **CHƯA ĐO** (đề chỉ yêu cầu `go version`; đã xác nhận `~/go` ghi được).
- `gradle` build Android / `docker ps` / kiểm quyền socket Docker: **CHƯA ĐO** (ngoài phạm vi đề).
- Chạy `--version` cho các công cụ phụ của P1 (`rustc`, `rustup`, `java`, `adb`, `python3`, `git`, `make`, `curl`, `ssh`, `docker`, `bwrap`, `jq`, `yarn`, `sqlite3`): **CHƯA ĐO** (chỉ kiểm `command -v`).
- Đối chiếu host bên ngoài sandbox cho `pnpm`, `gradle`, `gh`, `rg`: **CHƯA ĐO** (đang chạy bên trong sandbox).

---

## 4. Kết luận ngắn

1. **Đã khắc phục hoàn toàn lỗi chính của P1:** `flutter --version`, `dart --version`, `flutter analyze`, `flutter test test/agy_account_picker_wiring_test.dart`, `node --version`, `npm --version`, `npx --version` đều **`RC=0`**. Cả 8 thư mục toolchain/cache dưới `$HOME` (`~/.pub-cache`, `~/.cargo/registry`, `~/.cargo/git`, `~/.rustup`, `~/flutter/bin/cache`, `~/.gradle`, `~/.nvm`, `~/go`) đều ghi/xóa thành công (`TOUCH_RC=0`, `RM_RC=0`).
2. **Cách ly vẫn đạt:** `/usr/local` vẫn chỉ đọc (`RC=1`, đúng kỳ vọng). `~/.ssh`, `~/.git-credentials`, `~/.claude` không tồn tại; `~/.codex` chỉ còn stub rỗng 0 byte từ profile sandbox cũ, không phải `~/.codex` thật. Không có biến `TOKEN`/`KEY`/`SECRET`/`PASSWORD` nào ngoài `ANTIGRAVITY_CSRF_TOKEN` của hub.
3. **Điểm còn giữ nguyên / chưa đổi so với P1:**
   - `/var/tmp` vẫn `Read-only file system` (`TOUCH_RC=1`).
   - 11 biến môi trường toolchain (`PUB_CACHE`, `FLUTTER_ROOT`, `CARGO_HOME`, `RUSTUP_HOME`, `GOPATH`, `GOROOT`, `NVM_DIR`, `ANDROID_HOME`, `ANDROID_SDK_ROOT`, `JAVA_HOME`, `GRADLE_USER_HOME`) vẫn `UNSET`.
   - `pnpm`, `gradle`, `gh`, `rg` vẫn không có trong `PATH` (ngược lại `yarn` và `sqlite3` nay đã có trong `PATH`).
   - Binary `server/target/release/muop-agent-server` được gắn `ro` để bảo vệ trong khi cây project vẫn `rw`.
