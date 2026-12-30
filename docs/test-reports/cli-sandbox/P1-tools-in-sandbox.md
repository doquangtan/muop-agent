# P1 — Đo công cụ TRONG sandbox Pi (`sb-736e274708b3`)

- **Thời điểm đo:** 2026-12-29 (11:33–11:35 +07:00)
- **Thư mục project:** `/home/john/Documents/muop-ecosystem/muop-agent`
- **Tài khoản sandbox:** `Pi` (`sb-736e274708b3`)
- **Phạm vi:** Chỉ đo và ghi lại, không sửa mã nguồn. Đã dọn mọi file tạm (`/tmp/p1crate`, `/tmp/p1repo`, file `.p1_write_test_*`, log `/tmp/p1_*`).

> Lưu ý trung thực: không in giá trị của bất kỳ biến môi trường nào ngoài `PATH`, `HOME`, `LANG`.

---

## Bảng kết quả đo (Nhóm A–F)

| Nhóm | Mục | Kết quả | Lỗi (nguyên văn rút gọn) | Nghi nguyên nhân |
| :--- | :--- | :--- | :--- | :--- |
| A | `flutter` (`/home/john/flutter/bin/flutter`) | FAIL (RC=1) | `update_engine_version.sh: line 71: /home/john/flutter/bin/cache/engine.stamp.tmp.1225: Read-only file system` / `line 78: .../engine.realm: Read-only file system` (stdout rỗng) | `/home/john/flutter` gắn `ro` qua `--ro-bind-try` (`server/src/agy_sandbox/bwrap.rs:27-36`) |
| A | `dart` (`/home/john/flutter/bin/dart`) | FAIL (RC=1) | Tương tự `flutter`: `.../flutter/bin/cache/engine.stamp.tmp.1246: Read-only file system` / `engine.realm: Read-only file system` (stdout rỗng) | Wrapper `dart` trong Flutter SDK gọi `update_engine_version.sh` ghi vào `flutter/bin/cache` đang `ro` |
| A | `cargo` (`/home/john/.cargo/bin/cargo`) | OK (RC=0) | `cargo 1.100.0 (3acc79c0c 2026-11-05)` | Binary sẵn có trong `.cargo/bin` (`ro`), đủ để chạy lệnh đọc/dùng cache có sẵn |
| A | `rustc` (`/home/john/.cargo/bin/rustc`) | OK (RC=0) | `rustc 1.100.0 (0ef1bc386 2026-11-09)` | Gắn `ro` từ `/home/john/.cargo` |
| A | `rustup` (`/home/john/.cargo/bin/rustup`) | OK (RC=0) | `rustup 1.29.3 (edbc831ce 2026-11-02)` | Đọc phiên bản được; cập nhật toolchain chưa đo (thư mục `~/.rustup` đang `ro`) |
| A | `node` | FAIL (MISSING) | Không tìm thấy trong `PATH` | `~/.nvm/versions/node/{v22.21.1,v24.12.0}/bin` CÓ tồn tại nhưng `NVM_DIR` bị unset và `sandbox_path` không thêm bin của nvm vào `PATH` (`bwrap.rs:669-674`) |
| A | `npm` | FAIL (MISSING) | Không tìm thấy trong `PATH` | Tương tự `node` (có trong `~/.nvm/versions/node/*/bin`) |
| A | `npx` | FAIL (MISSING) | Không tìm thấy trong `PATH` | Tương tự `node` (có trong `~/.nvm/versions/node/*/bin`) |
| A | `pnpm` | FAIL (MISSING) | Không tìm thấy trong `PATH` hoặc `~/.nvm/versions/node/*/bin` | Không có trong `PATH` và không có trong bản node đã kiểm |
| A | `yarn` | FAIL (MISSING) | Không tìm thấy trong `PATH` | Có trong `~/.nvm/versions/node/v22.21.1/bin/yarn`, bị ẩn do không đưa nvm bin vào `PATH` |
| A | `go` (`/usr/bin/go`) | OK (RC=0) | `go version go1.26.8 linux/amd64` | Cài ở `/usr/bin` (gắn từ `--ro-bind / /`) |
| A | `java` (`/usr/bin/java`) | OK (RC=0) | `openjdk version "17.0.21.1" 2026-11-17` | Cài ở `/usr/bin`; `JAVA_HOME` không được set |
| A | `gradle` | FAIL (MISSING) | Không tìm thấy trong `PATH`, `~/.local/bin`, `/usr/local/bin`, `/snap/bin`, `~/.cargo/bin`, `~/go/bin` | Không có binary `gradle` toàn cục (không kiểm được host bên ngoài sandbox) |
| A | `adb` (`/usr/bin/adb`) | OK (RC=0) | `Android Debug Bridge version 1.0.41 Version 34.0.5-debian` | Cài ở `/usr/bin` |
| A | `python3` (`/usr/bin/python3`) | OK (RC=0) | `Python 3.14.4` | Cài ở `/usr/bin` |
| A | `git` (`/usr/bin/git`) | OK (RC=0) | `git version 2.53.0` | Cài ở `/usr/bin` |
| A | `gh` | FAIL (MISSING) | Không tìm thấy trong `PATH`, `~/.local/bin`, `/usr/local/bin`, `/snap/bin`, `~/.cargo/bin`, `~/go/bin` | Chưa cài trên host hoặc nằm ngoài các thư mục đã kiểm (không kiểm được host ngoài sandbox) |
| A | `make` (`/usr/bin/make`) | OK (RC=0) | `GNU Make 4.4.1` | Cài ở `/usr/bin` |
| A | `curl` (`/usr/bin/curl`) | OK (RC=0) | `curl 8.18.0` | Cài ở `/usr/bin` |
| A | `ssh` (`/usr/bin/ssh`) | OK (RC=0) | `OpenSSH_10.2p1 Ubuntu-2ubuntu3.8` | Cài ở `/usr/bin` |
| A | `docker` (`/usr/bin/docker`) | OK (RC=0) | `Docker version 29.5.0, build 98f1464` | Chỉ kiểm `--version`; chưa kiểm quyền socket Docker |
| A | `bwrap` (`/usr/bin/bwrap`) | OK (RC=0) | `bubblewrap 0.11.1` | Cài ở `/usr/bin` |
| A | `sqlite3` | FAIL (MISSING) | Không tìm thấy trong `PATH`, `~/.local/bin`, `/usr/local/bin`, `/snap/bin`, `~/.cargo/bin`, `~/go/bin` | Chưa cài trên host hoặc nằm ngoài các thư mục đã kiểm |
| A | `jq` (`/usr/bin/jq`) | OK (RC=0) | `jq-1.8.1` | Cài ở `/usr/bin` |
| A | `rg` | FAIL (MISSING) | Không tìm thấy trong `PATH`, `~/.local/bin`, `/usr/local/bin`, `/snap/bin`, `~/.cargo/bin`, `~/go/bin` | Chưa cài trên host hoặc nằm ngoài các thư mục đã kiểm |
| B | `<project>` (`/home/john/Documents/muop-ecosystem/muop-agent`) | OK | (touch & rm thành công, RM_RC=0) | Mount `rw` |
| B | `$HOME` (`/home/john`) | OK | (touch & rm thành công, RM_RC=0) | Profile `home_dir` bind `rw` lên `/home/john` |
| B | `$HOME/.cache` | N/A | Không tồn tại (`not exists`) | Profile mới chưa có `~/.cache` |
| B | `$HOME/.config` | OK | (touch & rm thành công, RM_RC=0) | Nằm dưới profile `home_dir` `rw` |
| B | `$HOME/.pub-cache` | FAIL (RC=1) | `touch: cannot touch '/home/john/.pub-cache/.p1_write_test_826': Read-only file system` | Mount `ro` (`bwrap.rs:30`) |
| B | `$HOME/.cargo/registry` | FAIL (RC=1) | `touch: cannot touch '/home/john/.cargo/registry/.p1_write_test_826': Read-only file system` | `/home/john/.cargo` mount `ro` (`bwrap.rs:28`) |
| B | `$HOME/.cargo/git` | FAIL (RC=1) | `touch: cannot touch '/home/john/.cargo/git/.p1_write_test_826': Read-only file system` | `/home/john/.cargo` mount `ro` (`bwrap.rs:28`) |
| B | `$HOME/.rustup` | FAIL (RC=1) | `touch: cannot touch '/home/john/.rustup/.p1_write_test_826': Read-only file system` | Mount `ro` (`bwrap.rs:29`) |
| B | `$HOME/flutter/bin/cache` | FAIL (RC=1) | `touch: cannot touch '/home/john/flutter/bin/cache/.p1_write_test_826': Read-only file system` | `/home/john/flutter` mount `ro` (`bwrap.rs:31`) |
| B | `$HOME/.gradle` | FAIL (RC=1) | `touch: cannot touch '/home/john/.gradle/.p1_write_test_826': Read-only file system` | Mount `ro` (`bwrap.rs:34`) |
| B | `$HOME/.nvm` | FAIL (RC=1) | `touch: cannot touch '/home/john/.nvm/.p1_write_test_826': Read-only file system` | Mount `ro` (`bwrap.rs:32`) |
| B | `$HOME/go` | FAIL (RC=1) | `touch: cannot touch '/home/john/go/.p1_write_test_826': Read-only file system` | Mount `ro` (`bwrap.rs:33`) |
| B | `/tmp` | OK | (touch & rm thành công, RM_RC=0) | `--tmpfs /tmp` (`rw`) |
| B | `/var/tmp` | FAIL (RC=1) | `touch: cannot touch '/var/tmp/.p1_write_test_826': Read-only file system` | Nằm dưới `--ro-bind / /` (`bwrap.rs:432`), không có tmpfs/bind `rw` |
| B | `/usr/local` | FAIL (RC=1) | `touch: cannot touch '/usr/local/.p1_write_test_826': Read-only file system` | Nằm dưới `--ro-bind / /` (kỳ vọng `ro` đối với user thường) |
| C | `cd server && cargo check` | OK (RC=0) | `Finished dev profile ... in 0.51s` (lần 2: `0.30s`), 64 warnings, không lỗi | `Cargo.lock` và crate đã có sẵn trong `~/.cargo/registry` và `server/target`; chưa thử tải crate mới |
| C | `cd <project> && flutter analyze` | FAIL (RC=1) | `/home/john/flutter/bin/internal/update_engine_version.sh: line 71: /home/john/flutter/bin/cache/engine.stamp.tmp.1185: Read-only file system` / `line 78: .../engine.realm: Read-only file system` | `/home/john/flutter` gắn `ro`; script khởi động của Flutter bắt buộc ghi `engine.stamp` và `engine.realm` |
| C | `cargo new /tmp/p1crate && cd /tmp/p1crate && cargo test` | OK (RC=0) | `Compiling p1crate v0.1.0`, `test result: ok. 0 passed; 0 failed` | `/tmp` ghi được và crate không có dependency ngoài |
| C | `cd <project> && flutter test test/agy_account_picker_wiring_test.dart` | FAIL (RC=1) | `update_engine_version.sh: line 71: .../flutter/bin/cache/engine.stamp.tmp.1205: Read-only file system` / `line 78: .../engine.realm: Read-only file system` | File test tồn tại (7546 bytes), nhưng bị chặn ngay ở bước khởi động Flutter SDK do `ro` |
| C | `npm --version` & `node -e "console.log(1)"` | FAIL (RC=127) | `bash: line 2: npm: command not found` / `bash: line 3: node: command not found` | `~/.nvm/versions/node/{v22.21.1,v24.12.0}/bin` không có trong `PATH` và `NVM_DIR` bị unset |
| C | `git -C <project> status` | OK (RC=0) | Không lỗi (working tree sạch) | Project mount `rw` |
| C | `git init /tmp/p1repo && git commit` | OK (RC=0) | `[master (root-commit) b8141c6] p1 test` (`user.name` và `user.email` đọc được từ `~/.gitconfig` gắn `ro`) | `/tmp` ghi được và `~/.gitconfig` gắn `ro` đủ cho git commit |
| C | `go version` | OK (RC=0) | `go version go1.26.8 linux/amd64` | `/usr/bin/go` đọc được; chưa thử `go mod download`/`go build` có ghi `~/go` |
| D | `PATH` | OK (đã ghi) | Xem mục "Chi tiết Nhóm D" bên dưới | Thiếu `~/.nvm/versions/node/*/bin` |
| D | `HOME` / `LANG` | OK (đã ghi) | `HOME=/home/john`, `LANG=en_US.UTF-8` | Đúng theo `build_env` |
| D | 13 biến toolchain/XDG | PARTIAL | 11/13 `UNSET`, chỉ `XDG_CACHE_HOME` và `XDG_CONFIG_HOME` là `SET` | `build_env` (`bwrap.rs:711`) dùng `env_clear()` và không kế thừa/set các biến toolchain |
| E | Điểm gắn `ro` (`/proc/self/mountinfo`) | OK (75 mục) | Gồm `/`, `/home/john/{Android,.cargo,.codex/.../codex,flutter,.gitconfig,go,.gradle,.lmstudio/bin,.local/bin,.nvm,.pub-cache,.rustup,...}` và `/snap/*`, `/sys/*`, `/proc` | Chủ ý `--ro-bind / /` và `DEFAULT_TOOLCHAIN_REL_DIRS` dùng `--ro-bind-try` (`bwrap.rs:27-36, 432`) |
| E | `id` & `NoNewPrivs`/`CapEff` | OK | `uid=1000(john) gid=1000(john) groups=1000(john),65534(nogroup)x13`; `CapEff: 0000000000000000`; `NoNewPrivs: 1` | Bình thường cho sandbox user namespace unprivileged |
| F | Quyền công cụ của agy | OK (không bị chặn) | Không có lần nào agy từ chối hoặc hỏi quyền khi chạy lệnh hay ghi file trong phiên này | Mọi lỗi đều là lỗi OS (`Read-only file system` / `command not found`), không phải từ chối quyền của agy |

### Các hạng mục `CHƯA ĐO` (và lý do)

- `cargo` tải crate mới / `cargo fetch` / `cargo update`: **CHƯA ĐO** (tránh sửa `Cargo.lock` hoặc mạng; dự đoán FAIL do `~/.cargo/registry` và `~/.cargo/git` đang `ro`).
- `rustup update` / `rustup component add`: **CHƯA ĐO** (chỉ kiểm `--version`; dự đoán FAIL do `~/.rustup` đang `ro`).
- `flutter pub get`: **CHƯA ĐO** (chỉ kiểm `flutter --version`, `flutter analyze`, `flutter test`; dự đoán FAIL cả ở `update_engine_version.sh` lẫn `~/.pub-cache` `ro`).
- `go mod download` / `go build` có module ngoài: **CHƯA ĐO** (đề chỉ yêu cầu `go version`; dự đoán FAIL do `~/go` đang `ro`).
- `gradle` build Android / tải dependency: **CHƯA ĐO** (`gradle` không có trong `PATH`, `~/.gradle` và `~/Android` đang `ro`, `ANDROID_HOME`/`JAVA_HOME`/`GRADLE_USER_HOME` đều `UNSET`).
- `docker ps` / quyền socket Docker: **CHƯA ĐO** (đề chỉ yêu cầu `--version`).
- So sánh bên ngoài sandbox xem `gh`, `sqlite3`, `rg`, `gradle`, `pnpm` có được cài ở đường dẫn khác trên host hay không: **CHƯA ĐO** (worker đang chạy bên trong sandbox).

---

## Chi tiết Nhóm D (Môi trường)

### `PATH` (nguyên văn)
```text
/home/john/.gemini/antigravity/bin:/home/john/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/games:/usr/local/games:/snap/bin:/home/john/.lmstudio/bin:/home/john/.cargo/bin:/home/john/go/bin:/home/john/flutter/bin:/home/john/.pub-cache/bin
```

### `HOME` và `LANG`
```text
HOME=/home/john
LANG=en_US.UTF-8
```

### Danh sách TÊN biến môi trường (`env | cut -d= -f1 | sort`)
```text
_
AGY_ENABLE_HUB
ANTIGRAVITY_AGENT
ANTIGRAVITY_AGENTAPI_EXE
ANTIGRAVITY_APP_DATA_DIR
ANTIGRAVITY_CONVERSATION_ID
ANTIGRAVITY_CSRF_TOKEN
ANTIGRAVITY_LS_ADDRESS
ANTIGRAVITY_LS_VERSION
ANTIGRAVITY_ROOT_CONVERSATION_ID
ANTIGRAVITY_SOURCE_METADATA
ANTIGRAVITY_TRAJECTORY_ID
DBUS_SESSION_BUS_ADDRESS
GIT_EDITOR
GIT_PAGER
HOME
LANG
MUOP_AGY_ACCOUNT
MUOP_AGY_HOST
PAGER
PATH
PWD
SHLVL
TERM
XDG_CACHE_HOME
XDG_CONFIG_HOME
XDG_DATA_HOME
```

### Kiểm tra 13 biến môi trường yêu cầu
| Biến | Trạng thái |
| :--- | :--- |
| `PUB_CACHE` | `UNSET` |
| `FLUTTER_ROOT` | `UNSET` |
| `CARGO_HOME` | `UNSET` |
| `RUSTUP_HOME` | `UNSET` |
| `GOPATH` | `UNSET` |
| `GOROOT` | `UNSET` |
| `NVM_DIR` | `UNSET` |
| `ANDROID_HOME` | `UNSET` |
| `ANDROID_SDK_ROOT` | `UNSET` |
| `JAVA_HOME` | `UNSET` |
| `GRADLE_USER_HOME` | `UNSET` |
| `XDG_CACHE_HOME` | `SET` |
| `XDG_CONFIG_HOME` | `SET` |

---

## Chi tiết Nhóm E (Mount & Quyền)

- `id`: `uid=1000(john) gid=1000(john) groups=1000(john),65534(nogroup),65534(nogroup),65534(nogroup),65534(nogroup),65534(nogroup),65534(nogroup),65534(nogroup),65534(nogroup),65534(nogroup),65534(nogroup),65534(nogroup),65534(nogroup),65534(nogroup)`
- `/proc/self/status`:
  ```text
  CapEff:	0000000000000000
  NoNewPrivs:	1
  ```
- Tổng số điểm gắn `ro`: **75** (`awk '{ if ($6 ~ /(^|,)ro(,|$)/) print $5, $6 }' /proc/self/mountinfo | sort -u`).

<details>
<summary>Danh sách đầy đủ 75 điểm gắn `ro`</summary>

```text
/boot/efi ro,nosuid,nodev,relatime
/dev/hugepages ro,nosuid,nodev,relatime
/dev/mqueue ro,nosuid,nodev,noexec,relatime
/dev/pts ro,nosuid,nodev,noexec,relatime
/dev ro,nosuid,nodev
/dev/shm ro,nosuid,nodev
/home/john/Android ro,nosuid,nodev,relatime
/home/john/.cargo ro,nosuid,nodev,relatime
/home/john/.codex/packages/standalone/releases/0.179.0-x86_64-unknown-linux-musl/bin/codex ro,nosuid,nodev,relatime
/home/john/flutter ro,nosuid,nodev,relatime
/home/john/.gitconfig ro,nosuid,nodev,relatime
/home/john/go ro,nosuid,nodev,relatime
/home/john/.gradle ro,nosuid,nodev,relatime
/home/john/.lmstudio/bin ro,nosuid,nodev,relatime
/home/john/.local/bin/agy ro,nosuid,nodev,relatime
/home/john/.local/bin ro,nosuid,nodev,relatime
/home/john/.local/share/bauh/appimage/installed/navicat_premium_16_en/Navicat_Premium_16_en-x86_64.AppImage ro,nosuid,nodev,relatime
/home/john/.local/share/bauh/appimage/installed/rawtherapee_5.12_release/RawTherapee_5.12_release.AppImage ro,nosuid,nodev,relatime
/home/john/.local/share/muop-agent/uploads ro,nosuid,nodev,relatime
/home/john/.nvm ro,nosuid,nodev,relatime
/home/john/.pub-cache ro,nosuid,nodev,relatime
/home/john/.rustup ro,nosuid,nodev,relatime
/proc ro,nosuid,nodev,noexec,relatime
/proc/sys/fs/binfmt_misc ro,nosuid,nodev,noexec,relatime
/ ro,nosuid,nodev,relatime
/run/credentials/systemd-journald.service ro,nosuid,nodev,noexec,relatime
/run/credentials/systemd-resolved.service ro,nosuid,nodev,noexec,relatime
/run ro,nosuid,nodev
/run/snapd/ns ro,nosuid,nodev
/run/user/1000/gvfs ro,nosuid,nodev,relatime
/run/user/1000 ro,nosuid,nodev,relatime
/snap/android-studio/256 ro,nosuid,nodev,relatime
/snap/android-studio/259 ro,nosuid,nodev,relatime
/snap/bare/5 ro,nosuid,nodev,relatime
/snap/core18/3267 ro,nosuid,nodev,relatime
/snap/core20/3015 ro,nosuid,nodev,relatime
/snap/core22/3177 ro,nosuid,nodev,relatime
/snap/core24/2307 ro,nosuid,nodev,relatime
/snap/core24/2322 ro,nosuid,nodev,relatime
/snap/core26/848 ro,nosuid,nodev,relatime
/snap/desktop-security-center/252 ro,nosuid,nodev,relatime
/snap/ffmpeg-2404/161 ro,nosuid,nodev,relatime
/snap/firefox/9313 ro,nosuid,nodev,relatime
/snap/firmware-updater/293 ro,nosuid,nodev,relatime
/snap/gaming-graphics-core24/13 ro,nosuid,nodev,relatime
/snap/gaming-graphics-core26/29 ro,nosuid,nodev,relatime
/snap/gaming-graphics-core26/6 ro,nosuid,nodev,relatime
/snap/gimp/563 ro,nosuid,nodev,relatime
/snap/gnome-3-28-1804/198 ro,nosuid,nodev,relatime
/snap/gnome-42-2204/263 ro,nosuid,nodev,relatime
/snap/gnome-46-2404/184 ro,nosuid,nodev,relatime
/snap/gnome-core26/40 ro,nosuid,nodev,relatime
/snap/gtk-common-themes/1535 ro,nosuid,nodev,relatime
/snap/localsend/43 ro,nosuid,nodev,relatime
/snap/mesa-2404/1839 ro,nosuid,nodev,relatime
/snap/mesa-2604/123 ro,nosuid,nodev,relatime
/snap/postman/360 ro,nosuid,nodev,relatime
/snap/prompting-client/286 ro,nosuid,nodev,relatime
/snap/snapd/28332 ro,nosuid,nodev,relatime
/snap/snapd-desktop-integration/403 ro,nosuid,nodev,relatime
/snap/snap-store/1522 ro,nosuid,nodev,relatime
/snap/telegram-desktop/7202 ro,nosuid,nodev,relatime
/snap/telegram-desktop/7206 ro,nosuid,nodev,relatime
/sys/firmware/efi/efivars ro,nosuid,nodev,noexec,relatime
/sys/fs/bpf ro,nosuid,nodev,noexec,relatime
/sys/fs/cgroup ro,nosuid,nodev,noexec,relatime
/sys/fs/fuse/connections ro,nosuid,nodev,noexec,relatime
/sys/fs/pstore ro,nosuid,nodev,noexec,relatime
/sys/kernel/config ro,nosuid,nodev,noexec,relatime
/sys/kernel/debug ro,nosuid,nodev,noexec,relatime
/sys/kernel/security ro,nosuid,nodev,noexec,relatime
/sys/kernel/tracing ro,nosuid,nodev,noexec,relatime
/sys ro,nosuid,nodev,noexec,relatime
/tmp/.mount_zaloexwHVP ro,nosuid,nodev,relatime
/tmp ro,nosuid,nodev
```

</details>

---

## TÓM TẮT nguyên nhân gốc (xếp theo mức độ ảnh hưởng)

1. **[Nghiêm trọng — chặn hoàn toàn Flutter/Dart] Toàn bộ thư mục toolchain & cache dưới `$HOME` bị gắn chỉ đọc (`--ro-bind-try`)**:
   - Bằng chứng: `server/src/agy_sandbox/bwrap.rs:27-36` liệt kê `.cargo`, `.rustup`, `.pub-cache`, `flutter`, `.nvm`, `go`, `.gradle`, `Android` trong `DEFAULT_TOOLCHAIN_REL_DIRS` và gắn `ro`.
   - Hậu quả trực tiếp đã tái hiện: `flutter --version`, `dart --version`, `flutter analyze`, `flutter test test/agy_account_picker_wiring_test.dart` đều **RC=1 ngay lập tức** do `/home/john/flutter/bin/internal/update_engine_version.sh:71,78` cố ghi vào `/home/john/flutter/bin/cache/engine.stamp.tmp.<pid>` và `engine.realm`.
   - Hậu quả gián tiếp: `.pub-cache`, `.cargo/registry`, `.cargo/git`, `.rustup`, `.gradle`, `.nvm`, `go` đều `Read-only file system` khi test `touch`. (`server cargo check` và `cargo new /tmp/p1crate && cargo test` chỉ pass vì không phải ghi vào `.cargo/registry` / `.rustup`.)

2. **[Cao — làm mất hoàn toàn Node/npm/npx/yarn] `NVM_DIR` bị xóa và `sandbox_path` không đưa bin của nvm vào `PATH`**:
   - Bằng chứng: `~/.nvm/versions/node/v22.21.1/bin` (có `node`, `npm`, `npx`, `yarn`, `yarnpkg`, `corepack`, `claude`, `ccr`) và `v24.12.0/bin` (`node`, `npm`, `npx`, `corepack`) đều tồn tại bên trong sandbox, nhưng `npm --version` và `node -e "console.log(1)"` trả `RC=127 (command not found)`.
   - Nguyên nhân trong code: `sandbox_path()` (`server/src/agy_sandbox/bwrap.rs:669-674`) chỉ thêm `.cargo/bin`, `go/bin`, `flutter/bin`, `.pub-cache/bin` vào `PATH`, bỏ sót `.nvm/versions/node/<ver>/bin`. Đồng thời `build_env()` dùng `env_clear()` và không giữ `NVM_DIR`.

3. **[Trung bình — thiếu biến môi trường toolchain] 11/13 biến môi trường chuẩn đều `UNSET`**:
   - `PUB_CACHE`, `FLUTTER_ROOT`, `CARGO_HOME`, `RUSTUP_HOME`, `GOPATH`, `GOROOT`, `NVM_DIR`, `ANDROID_HOME`, `ANDROID_SDK_ROOT`, `JAVA_HOME`, `GRADLE_USER_HOME` đều bị loại bởi `build_env()` (`server/src/agy_sandbox/bwrap.rs:711`).

4. **[Thấp–Trung bình] `/var/tmp` chỉ đọc (`ro`)**:
   - Nằm dưới `--ro-bind / /` (`server/src/agy_sandbox/bwrap.rs:432`), không có bind/tmpfs `rw` riêng như `/tmp`. Công cụ nào dùng `/var/tmp` thay vì `/tmp` sẽ lỗi `Read-only file system`.

5. **[Cần xác minh ngoài sandbox] Một số công cụ CLI không tìm thấy trong sandbox**:
   - `gh`, `sqlite3`, `rg`, `gradle`, `pnpm` không có trong `PATH` cũng như `~/.local/bin`, `/usr/local/bin`, `/snap/bin`, `~/.cargo/bin`, `~/go/bin`. Chưa đo ngoài sandbox để khẳng định là thiếu trên host hay do chưa gắn vào sandbox.

6. **[Không phải nguyên nhân trong phiên đo này] Quyền công cụ agy, `git`, và `cargo` cục bộ**:
   - agy không từ chối hay hỏi quyền lần nào; `git status`, `git init/commit` (đọc `~/.gitconfig` `ro`), `cargo check` và `cargo test` cục bộ đều hoạt động bình thường.
