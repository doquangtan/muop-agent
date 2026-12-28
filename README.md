## Ủng hộ

Nếu Mướp Agents hữu ích cho bạn, bạn có thể ủng hộ tác giả qua một trong các hình thức dưới đây (hoàn toàn tự nguyện).

<p align="center">
  <a href="https://buymeacoffee.com/johndylan1r" target="_blank" rel="noopener noreferrer"><img src="https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png" alt="Buy me a beer" style="height: 60px !important;width: 217px !important;" ></a>
</p>

<p align="center">
  <b>MoMo / VietQR / Napas 247</b><br>
  <img src="https://agents.muop.vn/assets/img/donate-qr.jpg" alt="Mã QR ủng hộ qua MoMo, VietQR và Napas 247" width="260">
</p>

---

# Mướp Agents (`muop-agent`)

**Một nơi để điều khiển mọi AI coding agent chạy trên máy của bạn, từ máy tính hoặc điện thoại.**

Mướp Agents gồm một **máy chủ Rust** chạy trên máy có agent và một **ứng dụng Flutter** làm giao diện (Linux, macOS, Android, iOS, web). Máy chủ làm việc thật: chạy agent, đọc lịch sử, quản lý tài khoản, quota, SSH, Docker, git. Ứng dụng chỉ hiển thị và gửi lệnh qua REST và Socket.IO. Dữ liệu nằm trên máy của bạn, không có dịch vụ đám mây trung gian.

- Website và bản tải: <https://agents.muop.vn>
- Tài liệu API: [`docs/API.md`](docs/API.md)
- Ghi chú phát hành: [`docs/`](docs) (`RELEASE_NOTES_*.md`)

## Dùng để làm gì

- **Chat với nhiều agent trong cùng một ứng dụng.** Claude Code, Antigravity (`agy`) và Codex. Chọn model và mức suy luận cho từng cuộc trò chuyện, đổi model giữa chừng mà vẫn giữ ngữ cảnh.
- **Theo dõi agent làm việc theo thời gian thực.** Từng token, từng tool call, file đã sửa, diff, sơ đồ subagent.
- **Điều phối nhiều model cho việc lớn (PM Mode).** Một model đóng vai quản lý dự án, chia việc, giao cho các model khác, rồi kiểm chứng kết quả. Bạn duyệt sơ đồ phân rã trước khi chạy.
- **Làm việc từ xa mà không rời agent.** Điều khiển bằng điện thoại, Telegram hoặc Zalo, kể cả khi bạn không ngồi trước máy.
- **Quản lý cả máy chủ từ một chỗ.** Terminal SSH, SFTP, Docker, git, tiến trình, màn hình máy chủ.

## Tính năng

### Chat và agent
- Chat realtime với Claude Code, `agy` và Codex; gửi kèm ảnh và tệp.
- Gửi chèn (`steer`) hoặc xếp hàng (`followUp`) khi lượt đang chạy.
- Phê duyệt kế hoạch (plan) và trả lời câu hỏi của agent ngay trong app.
- **Agent map**: sơ đồ Coordinator và các subagent, kèm trạng thái, thời lượng, token từng nhánh.
- Tự gửi lại khi chạm rate limit, hẹn giờ gửi tin, nhận lại lượt đang chạy sau khi server khởi động lại.
- Quota Claude, `agy`, Codex và cửa sổ ngữ cảnh (context) của từng cuộc trò chuyện.
- Ghim cuộc trò chuyện, chia sẻ lịch sử, thùng rác có khôi phục.

### PM Mode (điều phối đa model)
- PM chia việc thành các việc con, mỗi việc gắn một model, vai trò và danh sách file dự kiến sửa.
- Bạn duyệt sơ đồ rồi mới chạy, hoặc bật tự duyệt.
- Giới hạn độ sâu, số subagent, số việc chạy đồng thời; tự chuyển model khi lỗi hoặc hết quota.
- Bước **Kiểm chứng PM** (build, test) trước khi kết luận.

### Tài khoản và sandbox
- Đăng nhập Claude Code, `agy`, Codex ngay trong app.
- Nhiều tài khoản `agy`, mỗi tài khoản chạy trong sandbox `bwrap` với HOME riêng (Linux), hiện như mục "Agy · <tên>" trong menu model.

### Công cụ cho lập trình viên
- Trình duyệt file, diff, lịch sử commit, push nhánh.
- Đọc code như IDE cho Go, Dart, Rust: gấp mã, tô màu theo ngữ nghĩa, hover, nhảy tới định nghĩa và tham chiếu (LSP).
- Terminal SSH, SFTP, Docker qua SSH (xem log realtime), màn hình Tiến trình (CPU, RAM, kill).
- Xem và điều khiển màn hình máy chủ; điều khiển desktop qua trợ năng (AT-SPI trên Linux, AX trên macOS).

### Tích hợp
- **MCP `muop-agent`**: cho agent gọi ngược lại máy chủ (giao việc, kiểm chứng, màn hình, điều khiển desktop).
- **Telegram Bot** và **Zalo Bot**: nhắn riêng cho bot để chạy agent, chọn project, cuộc trò chuyện, model.
- **Dịch vụ proxy**: kết nối từ ngoài mạng nhà mà không mở cổng router (đăng nhập Google, TOTP, ghép cặp bằng OTP). Hoặc dùng Tailscale/NetBird.
- **Cập nhật OTA**: manifest ký Ed25519, có rollback.

## Kiến trúc

```
Ứng dụng Flutter (lib/)  ──REST + Socket.IO v4──►  Máy chủ Rust (server/)  ──►  agy · Claude Code · Codex
Linux · macOS · Android · iOS · web                cổng 8787 (web 8788)         SQLite, transcript, tiến trình CLI
```

| Phần | Công nghệ | Vai trò |
| :--- | :--- | :--- |
| `server/` | Rust, `axum`, `socketioxide`, `rusqlite`, `tokio` | Chạy và dừng agent, quét lịch sử, quota, tài khoản, SSH/Docker/git, bot, MCP, OTA |
| `lib/` | Flutter (Dart 3), `socket_io_client` | Giao diện thuần túy, không truy cập file hay chạy tiến trình cục bộ |

Ứng dụng chỉ nói chuyện với máy chủ qua mạng, nên cùng một mã chạy giống nhau trên desktop, điện thoại và web. Máy chủ chỉ phát sự kiện khi dữ liệu đổi, ứng dụng không polling.

```
muop-agent/
├── server/      # Máy chủ Rust (api/, socket/, chat/, delegation/, mcp/, ...)
├── lib/         # Ứng dụng Flutter (core/, features/<tính năng>/)
├── test/        # Test widget và unit
├── docs/        # API.md, handoff/ (tài liệu từng hệ con), ghi chú phát hành
├── packaging/   # deb, pkg macOS, AppImage, OTA, GNOME extension
├── website/     # Trang giới thiệu tĩnh
└── android/ ios/ linux/ macos/ web/   # runner từng nền tảng
```

## Cài đặt

Cần cài **máy chủ** trước, rồi mở ứng dụng và nhập địa chỉ máy chủ (mặc định cổng `8787`).

**Linux (Ubuntu/Debian amd64) và macOS (Apple Silicon):**

```bash
curl -fsSL https://agents.muop.vn/install.sh | sh
```

Chạy lại đúng lệnh này để nâng cấp. Trang [Tải về](https://agents.muop.vn/tai-ve.html) có thêm gói `.deb`, `.pkg`, `.apk` và `.ipa` (TrollStore), kèm SHA-256.

- **Chỉ cần máy chủ:** mở `http://<ip-máy-chủ>:8788` trên trình duyệt để dùng giao diện web.
- **Điện thoại:** cài app, nhập `http://<ip-máy-chủ>:8787`. Nếu tường lửa đang bật, mở cổng `8787`.
- **Kiểm tra máy chủ:** `curl http://<ip-máy-chủ>:8787/api/ping`.
- **Ngoài mạng nhà:** dùng dịch vụ proxy hoặc VPN mesh. Đừng mở cổng `8787` ra internet.

Lần đầu mở app, wizard **Khởi tạo** kiểm tra công cụ, cài `agy` và Claude Code, chọn thư mục project và đăng nhập.

## Phát triển

Yêu cầu: Rust (edition 2021), Flutter (Dart 3), `make`.

```bash
make server          # chạy máy chủ (cargo run --release, cổng 8787)
make run             # chạy ứng dụng Linux (flutter run -d linux)
make analyze         # flutter analyze + cargo check

make build-linux     # build Linux release và khởi động lại app
make build-server    # build binary máy chủ
make restart-daemon  # khởi động lại daemon systemd user
make build-apk       # build APK Android (ra muop-agent-release.apk)
make build-web       # build bản web cho cổng 8788

make deb             # đóng gói .deb (máy chủ + ứng dụng)
make deb-server      # đóng gói .deb chỉ có máy chủ
make appimage        # đóng gói AppImage
```

Quy ước chính:
- `flutter analyze` phải sạch; Rust phải qua `cargo check` và `cargo fmt --check`.
- Đổi API thì cập nhật `docs/API.md` và client Flutter cùng lúc.
- Không hardcode đường dẫn, tên user hay IP; công cụ ngoài được dò bằng `which`.
- Test PM Mode cô lập: `make test-pm-isolated` (không đụng daemon thật).

Quy tắc dành cho AI agent và tài liệu từng hệ con nằm ở [`AGENTS.md`](AGENTS.md) và [`docs/handoff/`](docs/handoff).

## Bảo mật

Máy chủ không có xác thực riêng trong mạng LAN. Chỉ dùng trong mạng tin cậy, qua VPN hoặc qua dịch vụ proxy. Token của Telegram/Zalo Bot được lưu trong cơ sở dữ liệu cục bộ của máy chủ (quyền `0600`); đừng dán chúng vào chat, ảnh chụp hay issue.
