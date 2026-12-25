# Kế hoạch cập nhật OTA (Linux & macOS)

## 1. Kiến trúc tổng thể

```text
VPS (manifest JSON đã ký Ed25519 + gói cài .deb / .pkg / binary)
  ↓ HTTPS
Rust Server (muop-agent-server)
  1. Tải manifest và xác minh chữ ký Ed25519 bằng public key nhúng sẵn.
  2. So sánh phiên bản hiện tại (infra::app_version) với bản mới trên manifest.
  3. Tải gói cài đặt về thư mục tạm và kiểm tra SHA-256.
  4. Chạy script cài đặt tách rời (detached) có cơ chế rollback nếu server mới không lên lại khỏe (/api/ping).
  ↓ REST + Socket.IO
Flutter Client
  - Hiển thị phiên bản hiện tại, phiên bản mới, tiến độ và trạng thái cập nhật.
  - Cung cấp nút kiểm tra, tải và kích hoạt cập nhật tại chỗ.
```

## 2. Đồng bộ phiên bản (Task T1)

- Nguồn phiên bản duy nhất: `pubspec.yaml` (`MAJOR.MINOR.PATCH+BUILD`).
- Khi biên dịch server, `Makefile` đổi `+` thành `-` và truyền `MUOP_APP_VERSION` (`MAJOR.MINOR.PATCH-BUILD`).
- `server/src/infra/app_version.rs`:
  - `app_version()` đọc `option_env!("MUOP_APP_VERSION")`, rơi về `CARGO_PKG_VERSION` nếu thiếu hoặc rỗng.
  - `parse_version(&str)` và `compare_versions(a, b)` chuẩn hóa và so sánh phiên bản số học (hỗ trợ `+` và `-`, thiếu build coi là `0`).
- `server/build.rs` khai báo `cargo:rerun-if-env-changed=MUOP_APP_VERSION` (không đọc `../pubspec.yaml` để build macOS/Docker musl độc lập với thư mục cha).
- `GET /api/ping` trả thêm trường `serverVersion`.

## 3. Quyết định mặc định

- **Quyền cài đặt**: trên desktop dùng hộp thoại `sudo` / `pkexec` khi cần quyền root để cài gói hệ thống.
- **Chữ ký bắt buộc**: manifest phải có chữ ký Ed25519 hợp lệ; thiếu hoặc sai chữ ký thì từ chối, không bỏ qua kiểm tra.
- **Thủ công**: người dùng chủ động kiểm tra và bấm cài đặt; không tự động tải/cài ngầm.
- **Client khác máy**: chỉ hiển thị thông báo có bản cập nhật mới, không tự kích hoạt cài đặt từ xa.

## 4. Lưu ý đóng gói tiếp theo

- `packaging/build-deb.sh` và `packaging/build-server-deb.sh` cần chuyển tiếp `MUOP_APP_VERSION` (đặc biệt `-e MUOP_APP_VERSION` vào `docker run` trong `build-server-deb.sh`).
- Xây dựng module xác minh manifest Ed25519, tải/xác minh SHA-256, script cài tách rời có rollback và API/UI điều khiển OTA ở các task tiếp theo.

## 5. Trạng thái triển khai & kiểm chứng (2026-12-25)

| Hạng mục | Trạng thái | Thành phần chính |
| :--- | :--- | :--- |
| **T1 — Đồng bộ phiên bản** | Đã xong | `pubspec.yaml` → `Makefile` (`MUOP_APP_VERSION`), `server/src/infra/app_version.rs`, `serverVersion` trong `GET /api/ping`, truyền phiên bản vào `packaging/build-deb.sh` & `build-server-deb.sh`. |
| **T2 — Chữ ký Ed25519 & phát hành** | Đã xong | `server/src/update/{sign,manifest,pubkey.txt}`, subcommand `release-keygen \| release-sign \| release-verify`, `packaging/release-manifest.sh`, `packaging/publish-web.sh` (`MUOP_UPDATE_KEY`, giữ gói cũ cho rollback), `make release-sign-check`. |
| **T3 — Script cài tách rời & rollback** | Đã xong | `packaging/update/apply-linux.sh`, `packaging/update/apply-macos.sh`, bộ test giả lập lệnh hệ thống `packaging/update/test-apply.sh` (23/23 PASS). |
| **T4 — Dịch vụ OTA & REST/Socket trên Server** | Đã xong | `server/src/update/{state,download,apply,service}.rs`, `server/src/api/update.rs` (`/api/update/{status,check,download,cancel,apply,config}`), sự kiện Socket.IO `update:status`, 31 unit test Rust (`cargo test update::`). |
| **T5 & T6 — Giao diện & điều khiển OTA trên Flutter** | Đã xong | `lib/features/update/{domain,data,presentation}` (`UpdateRepositoryImpl`, `UpdateSection`, `UpdateBanner`), widget & unit test `test/update_entities_test.dart`, `test/update_section_test.dart`. |
| **T7 — Kiểm thử đầu cuối cô lập & tài liệu** | Đã xong | `server/scripts/test_update_ota.py` (11/11 ca `a`–`k` PASS trên server `MUOP_ISOLATED=1`, không ảnh hưởng daemon cổng `8787`), tài liệu `docs/API.md` mục 26 và `AGENTS.md` mục 8.30. |

### Phần chưa kiểm chứng trên môi trường thật
- Cài đặt thật `.deb` / `.pkg` với quyền `sudo` / `admin` thật qua `systemd-run --user` / `launchctl submit`.
- Máy chủ và gói cài đặt trên macOS thật.
- Tương tác bằng mắt và chuột thật trên giao diện Flutter đã build khi daemon thật khởi động lại.
- Tải manifest và gói cài đặt qua HTTPS thật trên VPS công khai.
- Rollback thật khi gói `.deb` / `.pkg` mới làm daemon thật không lên lại khỏe trên `/api/ping`.
