# P2 — Baseline ngoài sandbox và rà mã

Đo trên máy Linux chạy daemon thật ngày 2026-12-29, cây mã `482ee79`. Scope tiến trình đo có `NoNewPrivs=0` và `Seccomp=0`. Kết quả trong sandbox agy Pi lấy từ [báo cáo D1](P1-tools-in-sandbox.md). Các kết luận cho Claude và Codex bên dưới dựa trên mã nguồn. Lượt chat thực tế ở chế độ `full` của hai provider này **CHƯA ĐO**.

## A. Vị trí và phiên bản công cụ

Đo `command -v` trong môi trường kế thừa từ `bash -lc`. Với công cụ đã tìm được trên đĩa, cột cuối ghi lần đo bổ sung bằng PATH riêng cho lệnh. `~` là `/home/john`. Phiên bản ghi từ lệnh trả mã 0.

| Công cụ | `command -v` từ shell đăng nhập | Phiên bản hoặc kết quả đo bổ sung |
| --- | --- | --- |
| flutter | Vắng, rc 1 | `~/flutter/bin/flutter`, Flutter 3.50.1 |
| dart | Vắng, rc 1 | `~/flutter/bin/dart`, Dart 3.14.0 |
| cargo | Vắng, rc 1 | `~/.cargo/bin/cargo`, 1.100.0 |
| rustc | Vắng, rc 1 | `~/.cargo/bin/rustc`, 1.100.0 |
| rustup | Vắng, rc 1 | `~/.cargo/bin/rustup`, 1.29.3 |
| node | Vắng, rc 1 | `~/.nvm/versions/node/v22.21.1/bin/node`, v22.21.1 |
| npm | Vắng, rc 1 | `~/.nvm/versions/node/v22.21.1/bin/npm`, 11.19.1 |
| npx | Vắng, rc 1 | `~/.nvm/versions/node/v22.21.1/bin/npx`, 11.19.1 |
| pnpm | Vắng, rc 1 | **CHƯA ĐO** phiên bản. Vắng trong các bin NVM đã liệt kê và các thư mục dò bổ sung |
| yarn | Vắng, rc 1 | `~/.nvm/versions/node/v22.21.1/bin/yarn`, 1.22.22 |
| go | `/usr/bin/go` | go1.26.8 linux/amd64 |
| java | `/usr/bin/java` | OpenJDK 17.0.21.1 |
| gradle | Vắng, rc 1 | Gradle 9.3.1 ở bản wrapper đã tải, `~/.gradle/wrapper/dists/gradle-9.3.1-all/9ot9r568e8zfvvd4mn8rbu1j0/gradle-9.3.1/bin/gradle`. Cùng bản đã ghim tại `android/gradle/wrapper/gradle-wrapper.properties:5` |
| adb | `/usr/bin/adb` | ADB 1.0.41, gói 34.0.5-debian. `~/Android/Sdk/platform-tools/adb` cũng có trên đĩa, bản đó **CHƯA ĐO** |
| python3 | `/usr/bin/python3` | 3.14.4 |
| git | `/usr/bin/git` | 2.53.0 |
| gh | Vắng, rc 1 | **CHƯA ĐO** phiên bản. Vắng trong các thư mục dò bổ sung |
| make | `/usr/bin/make` | GNU Make 4.4.1 |
| curl | `/usr/bin/curl` | 8.18.0 |
| ssh | `/usr/bin/ssh` | OpenSSH_10.2p1 Ubuntu-2ubuntu3.8, OpenSSL 3.5.5 |
| docker | `/usr/bin/docker` | 29.5.0, build 98f1464. Quyền socket **CHƯA ĐO** |
| bwrap | `/usr/bin/bwrap` | bubblewrap 0.11.1 |
| sqlite3 | Vắng, rc 1 | **CHƯA ĐO** phiên bản. Vắng trong các thư mục dò bổ sung |
| jq | `/usr/bin/jq` | jq-1.8.1 |
| rg | `~/.codex/packages/standalone/releases/0.179.0-x86_64-unknown-linux-musl/codex-path/rg` | ripgrep 16.0.0. Có nhờ PATH của phiên Codex này |

Các vị trí dò bổ sung gồm `~/.local/bin`, `~/go/bin`, `~/.cargo/bin`, `~/.nvm/versions/node/*/bin`, `~/.local/share/pnpm`, `~/.npm-global/bin`, `/usr/local/bin`, `/usr/bin` và `/snap/bin`. Tìm thấy Node, npm và npx ở cả NVM v22.21.1 và v24.12.0. Chọn v22.21.1 cho phép đo vì cùng thư mục có Yarn. Phiên bản npm và npx của bản v24 **CHƯA ĐO**.

## B. Quyền ghi

Mỗi phép đo dùng tên tạm duy nhất, `touch` rồi xóa ngay. Cả 10 thư mục đều có sẵn trên host.

| Thư mục | Host | D1 trong agy Pi |
| --- | --- | --- |
| `~/.cache` | OK | Chưa tồn tại trong profile |
| `~/.config` | OK | OK |
| `~/.pub-cache` | OK | Read-only file system |
| `~/.cargo/registry` | OK | Read-only file system |
| `~/.cargo/git` | OK | Read-only file system |
| `~/.rustup` | OK | Read-only file system |
| `~/flutter/bin/cache` | OK | Read-only file system |
| `~/.gradle` | OK | Read-only file system |
| `~/.nvm` | OK | Read-only file system |
| `~/go` | OK | Read-only file system |

## C. Kiểm tra build và test

Đặt `$HOME/.cargo/bin:$HOME/flutter/bin:$HOME/.nvm/versions/node/v22.21.1/bin` trước PATH chỉ trong shell kiểm tra. Dùng thư mục cha tạo bằng `mktemp -d` dưới `/tmp` cho crate `p2crate` để tránh đụng đường dẫn cố định `/tmp/p2crate`. Đã xóa thư mục cha và xác nhận các thư mục đo tạm đã được dọn.

| Lệnh | Host | D1 trong agy Pi |
| --- | --- | --- |
| `cd server && cargo check` | rc 0, 0,26 giây, 64 cảnh báo sẵn có. Ví dụ `unused_imports` ở `server/src/claude/code/transcript_index.rs:13` và `unreachable_code` ở `server/src/explore/mod.rs:230` | rc 0, 64 cảnh báo. Dependency và target đã có sẵn |
| `cargo new <tmp>/p2crate` và `cargo test` trong crate | rc 0 cả hai. Crate mẫu biên dịch, 0 test, 0 lỗi | rc 0 với crate mẫu tương đương |
| `flutter analyze` | rc 0, `No issues found!` trong 18,6 giây | rc 1, `Read-only file system` khi SDK ghi `bin/cache/engine.stamp.tmp.*` và `bin/cache/engine.realm` |
| `npm --version` | rc 0, 11.19.1 | rc 127, `npm: command not found` |

**CHƯA ĐO** tải dependency mới qua Cargo/Go/Gradle, cập nhật Rustup, tải SDK Android, `flutter pub get` độc lập và quyền truy cập socket Docker.

## D. PATH và môi trường

`pgrep -x muop-agent-server` trả về rỗng do tên tiến trình vượt giới hạn 15 ký tự của `comm`. Dùng `ss -lntp 'sport = :8787'` để xác định PID `1064490`, kiểm tên `/proc/<pid>/exe` rồi trích PATH và tên biến từ `/proc/<pid>/environ`. Giá trị các biến khác được bỏ ngay trong chương trình đọc.

**PATH daemon**

```text
/home/john/.local/bin:/home/john/.local/bin:/home/john/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/games:/usr/local/games:/snap/bin:/snap/bin:/home/john/.local/bin:/home/john/.lmstudio/bin:/home/john/.local/bin:/home/john/.lmstudio/bin:/home/john/.local/bin:/home/john/.lmstudio/bin
```

**PATH từ `bash -lc 'echo $PATH'`**

```text
/home/john/.local/bin:/home/john/.codex/packages/standalone/releases/0.179.0-x86_64-unknown-linux-musl/codex-path:/home/john/.local/bin:/home/john/.codex/tmp/arg0-linux/codex-arg0v7fUKt:/home/john/.codex/packages/standalone/releases/0.179.0-x86_64-unknown-linux-musl/codex-path:/home/john/.local/bin:/home/john/.local/bin:/home/john/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/games:/usr/local/games:/snap/bin:/snap/bin:/home/john/.local/bin:/home/john/.lmstudio/bin:/home/john/.local/bin:/home/john/.lmstudio/bin:/home/john/.local/bin:/home/john/.lmstudio/bin:/home/john/.local/bin:/home/john/.lmstudio/bin
```

So sánh sau khi bỏ trùng, daemon thiếu đúng hai mục của phiên Codex: `~/.codex/packages/standalone/releases/0.179.0-x86_64-unknown-linux-musl/codex-path` và `~/.codex/tmp/arg0-linux/codex-arg0v7fUKt`. Shell đăng nhập không thiếu mục nào của daemon. Cả hai PATH đều có `~/.local/bin` và `/snap/bin`. Cả hai đều vắng hai bin Node NVM, `~/.cargo/bin`, `~/flutter/bin`, `~/go/bin` và `~/Android/Sdk/platform-tools`. `go` và `adb` vẫn tìm thấy ở `/usr/bin`. D1 thấy sandbox tự bổ sung `~/.cargo/bin`, `~/go/bin`, `~/flutter/bin` và `~/.pub-cache/bin`. PATH của shell tương tác được server dò qua `$SHELL -ic` là luồng khác, giá trị riêng của luồng đó **CHƯA ĐO**.

**Tên biến trong daemon**

```text
DBUS_SESSION_BUS_ADDRESS DEBUGINFOD_URLS DESKTOP_SESSION DISPLAY GDMSESSION GLFW_IM_MODULE GNOME_DESKTOP_SESSION_ID GNOME_SETUP_DISPLAY GPG_AGENT_INFO GTK_MODULES HOME IM_CONFIG_ENTRY INVOCATION_ID JOURNAL_STREAM LANG LOGNAME MANAGERPID MANAGERPIDFDID MEMORY_PRESSURE_WATCH MEMORY_PRESSURE_WRITE PATH PWD QT_ACCESSIBILITY QT_IM_MODULE QT_IM_MODULES RUST_LOG SHELL SHLVL SSH_AUTH_SOCK SYSTEMD_EXEC_PID USER USERNAME WAYLAND_DISPLAY XAUTHORITY XDG_CONFIG_DIRS XDG_CURRENT_DESKTOP XDG_DATA_DIRS XDG_MENU_PREFIX XDG_RUNTIME_DIR XDG_SESSION_CLASS XDG_SESSION_DESKTOP XDG_SESSION_EXTRA_DEVICE_ACCESS XDG_SESSION_TYPE XMODIFIERS
```

| Biến | Shell đăng nhập | Daemon | D1 |
| --- | --- | --- | --- |
| `PUB_CACHE`, `FLUTTER_ROOT`, `CARGO_HOME`, `RUSTUP_HOME` | Vắng cả 4 | Vắng cả 4 | Vắng cả 4 |
| `GOPATH`, `GOROOT`, `NVM_DIR` | Vắng cả 3 | Vắng cả 3 | Vắng cả 3 |
| `ANDROID_HOME`, `ANDROID_SDK_ROOT`, `JAVA_HOME`, `GRADLE_USER_HOME` | Vắng cả 4 | Vắng cả 4 | Vắng cả 4 |

Cả 11 biến đều nằm ngoài danh sách kế thừa của `build_env`, nên giá trị của host sẽ bị bỏ nếu được cấu hình sau này và spec không đặt lại. Trên máy lúc đo, chính shell đăng nhập và daemon đều chưa có các biến đó.

## Chỗ gây hạn chế

| File:dòng | Hiện trạng | Đề xuất sửa |
| --- | --- | --- |
| `server/src/agy_sandbox/bwrap.rs:27–36,134–158,168–189,261–267,538–550` | Toàn bộ `.cargo`, `.rustup`, `.pub-cache`, `flutter`, `.nvm`, `go`, `.gradle`, `Android` có mount chỉ đọc. `BindSpec::for_host` để trống `extra_rw_binds`. D1 đã tái hiện tám lỗi ghi ở các cây toolchain. | Dùng chung bộ dựng đường dẫn toolchain cho ba provider. Đặt cache ghi được theo profile cho `CARGO_HOME` (gồm file khóa và `registry`/`git`), `PUB_CACHE`, `GRADLE_USER_HOME`, `GOCACHE`, `GOMODCACHE` và `npm_config_cache`. Gắn bộ thực thi đã cài để chạy. Cho phép cập nhật bằng `RUSTUP_HOME`, `NVM_DIR` hoặc SDK riêng có quyền ghi khi profile cần. |
| `server/src/agy_sandbox/bwrap.rs:432–493,498–581` | Gốc OS `--ro-bind / /`, `/tmp` tmpfs, HOME riêng gắn rw. Project và `extra_rw_binds` gắn trước toolchain ro. Một mount ro đến cùng đích hoặc thư mục cha ở phía sau có thể che mount rw trước đó. Đường dẫn ngoài HOME riêng, tmpfs hoặc project bind rw vẫn chịu mount nền. | Giữ gốc ro. Dựng mount cha ro trước rồi gắn rw cuối cho cache con được duyệt, đặc biệt đúng `<flutter>/bin/cache`, nơi Flutter ghi vào đường dẫn cạnh SDK. Dùng nguồn riêng theo profile ở các đích cần rw, giữ các đích binary/config chỉ đọc có chủ đích. Kiểm thử mount trùng đích, cha–con và project nằm trong HOME. |
| `server/src/agy_sandbox/bwrap.rs:174–187,275–334,663–700`; `server/src/infra/tools.rs:47–77,127–175`; `server/src/setup/install.rs:300–335` | `BindSpec::for_host` lấy PATH của daemon. `sandbox_path` bổ sung Cargo, Go, Flutter và Pub dưới HOME cố định, thiếu NVM Node và Android platform-tools. Mỗi `path_ro_binds` lấy thư mục PATH dưới HOME và tối đa 64 đích symlink từ các mục bên trong. Nó không tạo PATH mới từ kết quả phát hiện tool. `infra::tools` có PATH mở rộng và override, song phần bổ sung đó chưa được dùng để chuẩn bị PATH cho tool con trong sandbox. | Thêm hàm dò các bin cần dùng cho sandbox qua `infra::tools::locate_uncached` hoặc `resolve` cho `node`, `gh`, `go`, `flutter`, `adb`, `rg` và các công cụ cùng nhóm. Tôn trọng override và tool tìm thấy, bổ sung fallback NVM từ bản mặc định hợp lệ dưới `versions/node/*/bin` nếu chưa tìm ra. Dùng bin của cùng một bản Node cho node/npm/npx/yarn. Dùng đường dẫn `go` tìm thấy và thêm `GOPATH/bin` đã duyệt hoặc `~/go/bin`. Đưa thư mục bin và đích symlink cần thiết vào spec. Báo rõ khi thiếu `gh` hay công cụ khác. |
| `server/src/agy_sandbox/bwrap.rs:297–334,363–386,470–495,538–550` | Kiểm tra overlay hiện dùng đường dẫn tuyệt đối và so khớp tiền tố theo thành phần, chưa canonicalize tất cả nguồn và đích. Các thư mục PATH dưới HOME được xét theo đường dẫn đầu vào. | Xác thực cả nguồn và đích. Reject `..` và đường dẫn tương đối, canonicalize HOME, ứng viên và tổ tiên tồn tại gần nhất của đường dẫn chưa có. Xác nhận đích là lá được duyệt, nằm dưới HOME hoặc gốc toolchain ngoại lệ đã cấu hình, và từ chối HOME, tổ tiên HOME, gốc lưu profile, profile khác, thư mục xác thực, hoặc symlink ra ngoài gốc được phép. Kiểm tra quyền sở hữu nguồn trước bind rw. Dùng allowlist các đường dẫn cache cụ thể. |
| `server/src/agy_sandbox/bwrap.rs:39–59,711–756,787–809,924–930`; `server/src/cli_sandbox/wrap.rs:290–303` | Cả hai wrapper gọi `env_clear()`. `INHERITED_SAFE_ENV` giữ locale, terminal, múi giờ, proxy. `build_env` tự dựng HOME/XDG/PATH và cho spec/caller đặt thêm, ngoài HOME. Biến toolchain không được dựng. | Tạo env dựa trên các mount đã duyệt. `FLUTTER_ROOT`, `GOROOT`, `JAVA_HOME`, `ANDROID_HOME` và `ANDROID_SDK_ROOT` trỏ đến SDK hữu hình, hai biến Android cùng giá trị. Đặt `PUB_CACHE`, `CARGO_HOME`, `RUSTUP_HOME`, `GOPATH`, `NVM_DIR`, `GRADLE_USER_HOME` và cache phụ theo chế độ ghi cụ thể. Dùng HOME riêng cho `XDG_CONFIG_HOME` và `XDG_CACHE_HOME`. Dùng `extra_env` từ spec đã xác thực. |
| `server/src/cli_sandbox/wrap.rs:59–90,101–141,146–172,194–264`; `server/src/codex/mod.rs:550` | `base_spec` thêm thư mục chứa chính Claude hoặc Codex vào PATH, dùng lại toolchain ro và `extra_env` rỗng. `spec_for_claude_chat` thêm project/cwd, TODO và hai biến timeout Bash. `spec_for_short_query` dùng HOME riêng, không gắn project. Login thêm TERM/BROWSER. `spec_for_codex_app_server` gọi từ danh sách rỗng và lấy workspace đã cấu hình, `cwd` truyền cho lượt không tự thêm mount rw ngoài workspace. | Cho `base_spec` dùng bộ dựng toolchain/env chung. Giữ truy vấn ngắn và login với phạm vi ghi phù hợp. Kiểm tra project khi bắt đầu lượt trên app-server đã sống sẵn. Với project hợp lệ ngoài các mount hiện có, cấp mount đã duyệt ở lúc spawn hoặc báo lỗi chính xác. Kiểm tra lại khi bind spec đổi vì tiến trình cũ giữ namespace lúc spawn. |
| `server/src/agy_sandbox/bwrap.rs:526–535,552–570,781–785`; `server/src/api/agy_sandbox.rs:250–263`; `server/src/api/cli_sandbox.rs:140–167` | Git đọc cấu hình tác giả từ mount `.gitconfig` ro. Chia sẻ Git/SSH tùy cờ. Chạy `git` khác với dùng credential hoặc ghi cấu hình toàn cục. HOME riêng cũng che cấu hình `gh` của Main. D1 đã thử commit cục bộ thành công. | Tạo cấu hình tool riêng có quyền ghi khi cần thiết cho profile. Giữ cờ chia sẻ thông tin xác thực hiện có, kiểm riêng Git commit, SSH và `gh` đã đăng nhập. Docker/ADB dùng socket hoặc thiết bị là phép kiểm khác với `--version`. |
| `server/src/cli_sandbox/seed_claude.rs:44–53,97–125,202–226,305–390`; `server/src/api/cli_sandbox.rs:500–511` | Seed mặc định không khóa Bash hay ghi tệp. Nó tắt tự cập nhật mặc định, đăng ký MCP và giữ cấu hình đã có. Kế thừa `settings.json` mặc định tắt. Bật kế thừa sẽ lọc bí mật và bỏ `sandbox.enabled` nhưng giữ các trường khác như `permissions` hoặc `allowUnsandboxedCommands` nếu có. Profile cũ và cấu hình project có thể mang hạn chế hoặc bật sandbox lồng. Ảnh hưởng thực tế **CHƯA ĐO**. | Rà `copy_settings_once` và `seed_profile_home_with_inherit`. Giữ lựa chọn của người dùng, thông báo khi profile hoặc project bật sandbox lồng hay có chính sách chặn tool. Nếu cần đặt mặc định cho profile mới, dùng khóa được CLI bản đang cài hỗ trợ và kiểm lại cả ask lẫn full. |
| `server/src/cli_sandbox/seed_codex.rs:568–709,729–803`; `server/src/codex/mod.rs:120–165` | Seed mặc định chỉ đặt kho auth `file` và MCP. Kế thừa TOML mặc định tắt. Nhánh kế thừa bỏ `sandbox_mode` và `[sandbox_workspace_write]`, lọc bí mật, giữ các khóa khác nếu hợp lệ. Profile cũ được giữ. Ví dụ cấu hình shell hoặc chính sách local lưu trong profile có thể ảnh hưởng tiến trình con, tác động **CHƯA ĐO**. Policy sandbox của lượt do RPC đặt. | Rà `sanitize_inherited_config` và `seed_profile_home_with_inherit` đối với các khóa ảnh hưởng PATH/env của shell. Kiểm env tiến trình shell thực trong Codex. Giữ `externalSandbox`, auth theo tài khoản và cấu hình file hiện có. |
| `server/src/api/chat.rs:1034–1071,1120–1193,1216–1290`; `server/src/chat/args.rs:59–63,125–133,161–205`; `server/src/chat/codex_session.rs:49–90,431–437,1030–1045` | Claude/Codex xác thực accountId và trả lại tài khoản đã chọn, nhưng quyền dùng chung theo provider. Claude lưu một khóa DB. Codex đọc/ghi cấu hình app-server Main và khi chuyển full duyệt yêu cầu đang treo trên mọi lượt Codex. Đây là phạm vi thay đổi cài đặt rộng hơn accountId, không giải thích lỗi mount ro. | Nếu yêu cầu quyền riêng theo tài khoản, đổi đồng bộ GET/SET, nơi lấy mode lúc mở phiên/gửi lượt và phạm vi duyệt pending. Giữ giá trị hiện hành làm mặc định tương thích và kiểm thử đổi sandbox trong khi Main đang hỏi quyền. Nếu giữ quyền dùng chung, phản ánh rõ phạm vi trong API/UI. |
| `server/src/agy_account/hub.rs:155–186,302–369`; `server/src/chat/args.rs:65–73,105–122,285–289`; `server/src/api/chat.rs:1004–1009,1141–1167,1243–1250`; `server/src/chat/agy_cascade.rs:288–346,948–949` | Main spawn agy trực tiếp. Sandbox dùng `BindSpec::for_hub` và wrapper chung, nên kế thừa giới hạn mount/PATH/env. GET/SET quyền vào hub Account của đúng tài khoản, trong khi Cascade đọc preset một lần khi bắt đầu lượt từ hub Chat. Hai role là hai slot. Nếu đọc thất bại, Cascade xử lý như ask. Mức đồng bộ preset giữa hai hub đang sống **CHƯA ĐO**. | Kiểm GET preset của hai role trước và sau khi đổi qua API. Nếu lệch, đối soát preset tại hub Chat của đúng tài khoản ở thời điểm bắt đầu lượt. Xác nhận lần spawn mới nhận cấu hình toolchain. Giữ cài đặt và định tuyến hub Main độc lập với profile. |

## Quyền ở chế độ full

| Provider | Quyền công cụ theo mã | Quyền hệ thống tệp so với Main |
| --- | --- | --- |
| agy | Cả Main và sandbox cùng nhận diện TURBO/AUTO/NONE là full. `agy_set_preset_for` đặt TURBO trên hub của tài khoản. Khi hub Chat trả full, cùng nhánh tự duyệt các quyền đang chờ chạy lệnh, file, MCP và mạng. D1 quan sát tool agy chạy, các lỗi là `Read-only file system` hoặc `command not found`. Đồng bộ preset giữa hai role **CHƯA ĐO**. | Sandbox thấp hơn ở các mount ro và PATH/env của tiến trình. |
| Claude | Cùng `claude_full_access()` đi vào `claude_args` cho mọi tài khoản. Full ngoài plan dùng `--dangerously-skip-permissions`. Ask dùng kênh `can_use_tool` qua stdio. Plan giữ `--permission-mode plan`, không nhận cờ bypass. | Sandbox vẫn chịu mount và env của bwrap. Cấu hình project hoặc riêng của profile **CHƯA ĐO**. |
| Codex | Full dùng `approvalPolicy: "never"` và thread `sandbox: "danger-full-access"` cho cả hai. Main đặt turn `dangerFullAccess`, sandbox đặt turn `externalSandbox` với network enabled. Ask của sandbox giữ `on-request` và reviewer `user`. | Bwrap thực thi biên filesystem khi policy là `externalSandbox`. Full vẫn chịu mount ro và env đã lọc. |

## Bàn giao X1 và X2

- **X1, worker Rust hạ tầng.** Sửa `server/src/agy_sandbox/bwrap.rs` ở `BindSpec::for_host`, `default_toolchain_dirs`, `build_argv`, `is_safe_overlay_path`, `path_ro_binds`, `sandbox_path`, `build_env`. Tái sử dụng bộ dựng chung tại `server/src/cli_sandbox/wrap.rs` trong `base_spec` và ba hàm `spec_for_*` nêu trên. Ở `server/src/infra/tools.rs`, thêm chức năng dò bin theo tool cho wrapper; giữ hành vi mặc định của các caller Main. Dùng cache profile hoặc opt-in với các đường dẫn cụ thể: chia sẻ rw nguyên `.cargo`, `.nvm`, `.rustup` hoặc SDK có thể làm một profile thay binary/cache mà Main và profile khác thực thi. Tránh đưa thư mục tạm của Codex, thư mục credential, token hoặc env host chưa lọc vào mount/PATH. Chạy lại các phép A–C trên host và từng sandbox, gồm thử cache lạnh trong thư mục tạm có dependency được kiểm soát.
- **X2, worker Rust tích hợp provider.** Rà `server/src/cli_sandbox/seed_claude.rs` (`copy_settings_once`, `seed_profile_home_with_inherit`), `seed_codex.rs` (`sanitize_inherited_config`, `seed_profile_home_with_inherit`) và `server/src/api/cli_sandbox.rs:500` (`seed_account`) cho profile mới/cũ. Rà `server/src/api/chat.rs` (`handle_permission_mode_get/set`, `resolve_cli_permission_account`, `permission_hub`), `server/src/agy_account/hub.rs` (`start_new`, hai role) và `server/src/chat/agy_cascade.rs` (`agy_full_access`) cho quyền thực tế. Nếu tách quyền theo accountId, đồng bộ consumer trong `chat/args.rs` và `chat/codex_session.rs` để thay đổi sandbox không hạ/nâng quyền Main. Chạy lại so sánh ask/full, capture policy và kết quả tool trên cả Main và sandbox. Với agy, so GetPermissionSettings của Account và Chat của cùng profile.

Thay đổi của D2 chỉ gồm báo cáo này. Daemon vẫn chạy trong suốt phép đo.
