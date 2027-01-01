# HƯỚNG DẪN DÀNH CHO AI AGENT (AGENTS.md)
# DỰ ÁN: MƯỚP AGENT MONITOR (`muop-agent`)

> Tài liệu này được thiết kế dành riêng cho các AI Coding Agent (và nhà phát triển phần mềm) khi tiếp cận, phát triển, bảo trì và mở rộng mã nguồn trong kho lưu trữ **`muop-agent`**.

> **Cách dùng file này (tối ưu token).** File này chỉ giữ quy tắc luôn áp dụng và bảng mục lục ở mục 8. Chi tiết từng hệ con nằm ở `docs/handoff/<số mục>-*.md` (nguyên văn, số mục giữ như cũ nên tham chiếu "mục 8.x" trong code vẫn đúng). **Chỉ mở đúng file khi đụng hệ con đó** (cột "Đọc khi"). Khi thay đổi một hệ con, cập nhật file của nó, KHÔNG thêm đoạn dài vào file này (file này được nạp vào MỌI lượt chat, mỗi KB tốn token).

---

## 00. NGUYÊN TẮC UI/UX BẮT BUỘC (đọc trước khi thiết kế hoặc sửa giao diện)

> Áp dụng cho mọi thao tác người dùng: hẹn giờ, hủy, xác nhận, gửi, đóng/mở, lưu. Vi phạm các quy tắc dưới đây là lỗi, không phải "tùy chọn đẹp".

1. **Phản hồi ngay khi bấm.** Trong vòng một khung hình, giao diện phải cho thấy đang xử lý: spinner hoặc nhãn "Đang …" (ví dụ "Đang hẹn…", "Đang hủy lịch…"), nút liên quan bị khóa. Không được để người dùng bấm xong mà không thấy gì.
2. **Vẫn chờ máy chủ để đúng.** Trạng thái dữ liệu (danh sách lịch, đếm ngược, quyết định) chỉ đổi khi máy chủ xác nhận. Không cập nhật lạc quan rồi phải "lùi" lại khi lỗi. Trạng thái bận (quy tắc 1) là lớp hiển thị, không phải dữ liệu.
3. **Chuyển trạng thái tại chỗ, có animation.** Thẻ quyết định → đang hẹn → đếm ngược → đang hủy → thu gọn đều đổi ngay tại vị trí đó (`AnimatedSwitcher` / `AnimatedSize`), không biến mất rồi hiện lại ở chỗ khác. Thoát một khu vực thì thu gọn (`SizeTransition`), không cắt đột ngột. Mở khóa khung nhập cũng có animation.
4. **Đối soát sau mỗi thao tác.** Sau khi hẹn/hủy/gửi/bỏ qua, lấy trạng thái thật từ máy chủ (`GET` state). Không dựa riêng vào event socket, vì event có thể đến trễ hoặc bị lỡ khi mất kết nối. Socket dùng để đồng bộ nhiều máy/tab.
5. **Lỗi và timeout không được kẹt.** Khi lỗi hoặc quá giờ: báo lỗi rõ bằng tiếng Việt, tắt trạng thái bận, và đối soát để hiện đúng trạng thái thật (ví dụ "lịch đã được gửi", "lượt đã được xử lý").
6. **Khóa đúng chỗ, chống bấm đúp.** Khi một thao tác đang chạy, khóa đúng các nút liên quan. Khi có đếm ngược gửi lại hoặc hẹn giờ, khóa khung chat và giải thích lý do ở banner (`composer-blocked`).
7. **Tải lại khi mở lại.** Mở conversation, kết nối lại socket, hoặc mở lại app: tải trạng thái đang chờ từ máy chủ. Lịch đang chờ phải còn sau khi tắt app hoặc restart server (lưu DB).
8. **Không dùng hộp thoại tự bật cho trạng thái.** Thông báo "đang chờ / đã chạm giới hạn" hiện thành thẻ hoặc thanh tại chỗ (thanh ghim trên khung chat). Hộp thoại chỉ dùng khi người dùng chủ động mở để nhập liệu.
9. **Animation tôn trọng cài đặt giảm chuyển động.** Dùng `reduceMotionOf` (đứng yên, hiện ngay khi bật). Animation lặp dùng `ThrottledTicker` (quy tắc 8.5), không dùng `AnimationController` 60 khung/giây.
10. **Trạng thái rỗng và lỗi luôn có chữ.** Không để màn hình trống không giải thích. Mỗi trạng thái (rỗng, đang tải, lỗi, đang xử lý, thành công) có nhãn tiếng Việt ngắn gọn.

**Checklist trước khi báo xong một thay đổi UI:**
- [ ] Bấm xong có phản hồi ngay (trạng thái bận) trước khi server trả lời.
- [ ] Trạng thái chỉ đổi khi server xác nhận; chuyển trạng thái có animation, không mất chỗ.
- [ ] Có đối soát `GET` sau thao tác; lỗi/timeout không kẹt trạng thái bận.
- [ ] Đóng app/mở lại conversation vẫn thấy đúng trạng thái đang chờ.
- [ ] Có widget test cho từng chuyển trạng thái; `flutter analyze` sạch; build Linux và restart app.

## 0. PHẠM VI THAY ĐỔI (QUAN TRỌNG)

> **Client Flutter (root: `lib/`, `test/`, `android/`, `ios/`, `linux/`, `macos/`) là app duy nhất.**
> Mặc định chỉ thay đổi `server/` (Rust) và Flutter (`lib/`, `test/`) theo yêu cầu. Thay đổi API ở server phải được cập nhật thủ công ở client Flutter.

---

## 1. TỔNG QUAN HỆ THỐNG (SYSTEM OVERVIEW)

- **Tên dự án**: `muop-agent` (Mướp Agent Monitor & Chat Canvas)
- **Mục tiêu**: Nền tảng Giám sát thời gian thực và Trò chuyện trực tiếp với AI Coding Agent (tương tự Google Antigravity 2.0 IDE & Mobile Remote) phục vụ hệ sinh thái **`muop-ecosystem`** (đặc biệt là cặp song hành **`muop-erp-server` ↔ `muop-erp-app`**).
- **Hỗ trợ nền tảng**:
  - **Linux Desktop**: Giao diện máy bàn native hiệu năng cao, tích hợp quản trị nhiều workspace.
  - **Android Mobile**: Giao diện di động phản hồi mượt mà, kết nối qua mạng nội bộ LAN WiFi tới máy chủ.
- **Kiến trúc Hybrid (Pure Flutter Client + Rust Backend Engine)**:
  - **`server/` (Rust Engine)**: Máy chủ dịch vụ siêu nhẹ viết bằng Rust, lắng nghe tại `0.0.0.0:8787`. Đảm nhiệm toàn bộ việc quét CSDL SQLite `conversation_summaries.db`, phân tích logs `transcript.jsonl`, quản lý tiến trình CLI `agy`, và phát Socket.IO realtime.
  - **`lib/` (Flutter Client)**: Ứng dụng giao diện thuần túy (**Pure UI Client 100%**) xây dựng theo **nguyên tắc Apple Design & Human Interface Guidelines (HIG)** (kết hợp Material 3 styling tokens dưới tầng nền), hoàn toàn không chứa mã truy cập hệ thống file cục bộ. Mọi tương tác đều thông qua giao thức Socket.IO v4 và REST API tới Rust Server.

---

## 2. TECH STACK & CÁC THƯ VIỆN CHỦ ĐẠO

### 2.1. Backend Engine (`server/`)
| Phân hệ / Thư viện | Công nghệ / Crate | Ghi chú & Phiên bản |
| :--- | :--- | :--- |
| **Ngôn ngữ** | Rust | Edition `2021` |
| **Web Framework** | `axum = "0.7"` | REST API router hiệu năng cao, non-blocking |
| **Realtime Engine** | `socketioxide = "0.14"` | Hỗ trợ chuẩn Socket.IO v4, WebSocket & Polling fallback |
| **Bất đồng bộ** | `tokio = { version = "1", features = ["full"] }` | Multi-threaded async runtime |
| **Truy vấn SQLite** | `rusqlite = "0.31"` | Đọc trực tiếp `conversation_summaries.db` với `SQLITE_OPEN_READ_ONLY` |
| **Bóc tách Dữ liệu** | `regex = "1.10"`, `chrono = "0.4"` | Phân tích JSONL transcript, phân nhóm tool calls, regex subagent |
| **Serialization** | `serde = "1.0"`, `serde_json = "1.0"` | Chuyển đổi DTO JSON chuẩn `camelCase` cho client |
| **CORS Middleware** | `tower-http = { version = "0.5", features = ["cors"] }` | Cho phép kết nối an toàn từ mọi IP LAN |

### 2.2. Frontend Client (`lib/`)
| Phân hệ / Thư viện | Công nghệ / Package | Ghi chú & Phiên bản |
| :--- | :--- | :--- |
| **Framework** | Flutter SDK (Dart 3) | Apple Design System & Liquid Glass (macOS / HIG) |
| **Realtime Client** | `socket_io_client: ^3.0.2` | Kết nối WebSocket tới Rust Server `:8787` |
| **Mạng & HTTP** | Native `dart:io HttpClient` | Giao tiếp REST API phân trang và upload/download |
| **Đa nền tảng** | Linux Desktop & Android | Bản build Linux Release & APK Release di động |

---

## 3. CẤU TRÚC KHO LƯU TRỮ (REPOSITORY DIRECTORY LAYOUT)

```tree
muop-agent/
├── Makefile · pubspec.yaml · analysis_options.yaml · run-linux.sh · README.md
├── server/                  # Rust (Axum + Socket.IO), cổng 8787; bản web 8788
│   ├── scripts/             # test live (kịch bản cô lập `pm_isolated/`, `test_*.py`)
│   └── src/
│       ├── main.rs · models.rs · api/ (REST) · socket/ (Socket.IO) · infra/ (store SQLite, tools, platform)
│       ├── chat/ (lượt chat theo provider) · scanner/ (transcript, SQLite agy) · claude/ · codex/ · conversation_sync.rs
│       ├── agy_account/ · agy_auth/ · agy_hub.rs · claude_auth/ · codex_auth/ · local_auth/
│       ├── delegation/ (PM mode) · mcp/ · verify_job/ · context_usage/
│       ├── screen/ · desktop/ · ssh/ · sftp/ · docker/ · processes/ · lsp/ · explore/ · git/ · files/
│       └── setup/ · update/ (OTA) · telegram/ · zalobot/ · bot_http.rs · proxy_tunnel/ · trash/ · web.rs
├── lib/                     # Flutter Pure UI Client (không dart:io truy cập file máy chủ)
│   ├── main.dart · core/ (theme, widgets, network, di, state, storage)
│   └── features/<tính năng>/{domain,data,presentation}   # chat, sessions, dashboard, delegation, ...
├── test/                    # widget + unit test Flutter
├── docs/                    # API.md (REST/socket) · handoff/ (chi tiết mục 3, 4.4, 4.6, 8.x) · *_PLAN.md · RELEASE_NOTES_*.md
├── packaging/               # deb, pkg macOS, OTA (apply-*.sh), publish-web
└── android/ ios/ linux/ macos/ web/ packaging/gnome-extension/   # runner và tiện ích
```

Cây thư mục cũ (đã lỗi thời) ở `docs/handoff/3-cau-truc-kho-cu.md`.

---

## 4. CÁC NGUYÊN TẮC KIẾN TRÚC CỐT LÕI (CORE ARCHITECTURAL PATTERNS)

### 4.1. Nguyên tắc Client Thuần Túy (Pure UI Client vs. Headless Server Engine)
- **Quy tắc bất di bất dịch**:
  > Mã nguồn Flutter trong thư mục `lib/` **TUYỆT ĐỐI KHÔNG ĐƯỢC PHÉP** đọc ghi file hệ thống trên máy tính chủ, không import `dart:io` để quét thư mục `~/.gemini/antigravity`, và không chạy tiến trình shell trực tiếp.
  > Mọi dữ liệu phải đi qua Rust Server `:8787` thông qua REST API hoặc Socket.IO event.
- **Lý do**: Đảm bảo ứng dụng chạy đồng nhất 100% trên cả Android Mobile và Linux Desktop.

### 4.2. Giao thức Đồng bộ Realtime (Socket.IO + REST Paging)
- **Namespace mặc định**: `/`
- **Sự kiện Socket.IO**:
  - `snapshot:update`: Máy chủ tự động phát hiện thay đổi và broadcast trạng thái tổng thể xuống client.
  - `chat:send`: Client gửi yêu cầu trò chuyện kèm `conversation_id`, `prompt`, `project_path`, `model`.
  - `chat:stop`: Dừng khẩn cấp lượt xử lý đang chạy của Agent.
  - `chat:stream`: Server stream nội dung phản hồi theo thời gian thực (`token`, `tool_call`, `status`).
- **Không polling**: Flutter chỉ dùng WebSocket (`setTransports(['websocket'])`, không long-polling). Không thêm `Timer` gọi REST định kỳ; dữ liệu đổi thì server phát sự kiện, cần hỏi một lần thì dùng ack (`emitWithAck`, ví dụ `request-claude-pending`, `request-ai-questions`). Màn Docker nhận `docker:session:update` khi đang xem (room `docker-session:<id>`, server quét 10 giây, `docker/watch.rs`). Ngoại lệ đã biết: vòng long-poll `/api/screen/frame` của màn hình quay.
- **Chiến lược Merge Snapshot Thông minh (`_mergeNewerSteps`)**:
  - Khi snapshot định kỳ gửi về (mặc định giữ 100-150 steps gần nhất để payload nhẹ ~200KB), client **không được ghi đè làm mất các bước cũ đã được nạp qua phân trang**.
  - Hàm `_mergeNewerSteps` giữ nguyên toàn bộ steps lịch sử cũ và chỉ gộp thêm các steps mới phát sinh ở cuối danh sách.

### 4.3. Cơ chế Phân trang Lịch sử Cuộc trò chuyện (Conversation History Paging)
- **Yêu cầu cốt lõi**: Không tải toàn bộ transcript (thường hơn 2.500+ bước, nặng hàng chục MB) một lúc, tránh giật lag hoặc tràn bộ nhớ thiết bị di động.
- **Luồng hoạt động**:
  1. Ban đầu, app chỉ tải 100 bước gần nhất từ snapshot.
  2. Khi người dùng cuộn lên trên (`pixels >= maxScrollExtent - 240` trên `ListView(reverse: true)`):
     - App xác định `earliestStepIndex` hiện có.
     - Gọi API phân trang: `GET /api/session/steps?id=<sessionId>&before_step=<earliestStepIndex>&limit=50`.
  3. Phía Rust Server (`scanner.rs`):
     - Lọc các bước xảy ra trước `before_step`, lấy đúng 50 bước liền trước đó.
     - Trả về JSON gọn nhẹ `SessionStepsPageResponse` (`steps`, `hasMore`, `earliestStepIndex`, `totalSteps`).
  4. Phía Flutter Client:
     - Prepend (chèn lên đầu) 50 bước này vào danh sách `steps`.
     - Do dùng `ListView(reverse: true)`, vị trí cuộn của người dùng được giữ nguyên hoàn hảo, không bị nhảy hay giật về đáy.
     - Banner tải thêm tự nạp lặp lại khi còn nằm trong khung nhìn (`_maybeLoadOlderTurns`); khi `hasMore == false` hoặc trang không thêm bước mới thì banner bị ẩn.

### 4.4. Sơ đồ Agent map (`AgentMapScreen`, `lib/features/agent_map/`)
- Chip **Agent map · N** ở hàng actions của thẻ AI mở `AgentMapScreen`: gốc là Coordinator, mỗi nhánh là một lần gọi subagent thật (`spawned == true`, cha-con qua `parentId`, tối đa 4 tầng); trạng thái `running`/`completed`/`interrupted` suy từ transcript và hub. **Chi tiết: `docs/handoff/4.4-agent-map.md`** (đọc khi đụng sơ đồ hoặc lane).

### 4.5. Cơ chế Tương tác CLI Agent (`agy cli`)
- Để đảm bảo tính ổn định tuyệt đối và tránh lỗi giới hạn tài nguyên (429 Resource Exhausted) của các cầu nối tự động, hệ thống sử dụng trực tiếp CLI chính thức của Antigravity:
  ```bash
  /home/john/.local/bin/agy -p "<prompt>" --conversation "<conversation_id>"
  ```
- Tiến trình con được quản lý qua `tokio::process::Command`, cho phép theo dõi `Child` ID và hủy tiến trình an toàn khi nhận được lệnh `chat:stop`.
- Provider thứ ba là Codex (`codex:<model>-<mức>`): không dùng `agy`/`claude` CLI theo lượt mà nói chuyện JSON-RPC với `codex app-server` (mục 8.21).
- Provider thứ tư là opencode (`opencode:<providerID>/<modelID>`): nói chuyện HTTP/SSE với một `opencode serve` dùng chung (mục 8.38).
- **Cập nhật 2026-12-11** (mục 8.14): lượt agy chủ yếu đi qua hub (RPC Cascade, `chat/agy_cascade.rs`), không còn `agy -p`. Đường `agy acp` theo lượt chỉ còn làm dự phòng (lượt có ảnh, agent riêng, hub không chạy). Lượt Claude dùng một tiến trình sống cho mỗi cuộc hội thoại (`chat/claude_session.rs`).

### 4.6. Cơ chế Phê duyệt Kế hoạch (Plan Artifact Approval)
- agy: artifact kế hoạch `.md` có `RequestFeedback: true` → banner duyệt/góp ý. Claude: `ExitPlanMode` qua `can_use_tool` → `PlanPermissionCard`, `POST /api/chat/plan/answer` (`approve`/`feedback`/`cancel`), không hẹn giờ. **Chi tiết: `docs/handoff/4.6-phe-duyet-ke-hoach.md`** (đọc khi đụng duyệt plan hoặc vị trí banner).

---

## 5. CÁC QUY CHUẨN LẬP TRÌNH BẮT BUỘC (CODING CONVENTIONS)

### 5.1. Quy chuẩn Mã nguồn Flutter (`lib/`)
1. **Kiểm tra Phân tích Tĩnh (Static Analysis)**:
   > **BẮT BUỘC**: Mã nguồn Flutter phải luôn đạt trạng thái **CLEAN 100%** khi chạy:
   > ```bash
   > flutter analyze
   > # Kết quả bắt buộc: No issues found!
   > ```
   > Tuyệt đối không để tồn tại các cảnh báo `deprecated_member_use`, `unused_local_variable`, `missing_type_arguments`...
2. **Tuân thủ Chuẩn Apple Design & HIG (Human Interface Guidelines)**:
   - **Triết lý 2 tầng (Two-layer architecture)**: Phân định rạch ròi giữa *Content Layer* (nội dung tĩnh/danh sách cuộn, không lạm dụng hiệu ứng kính) và *Functional Layer* (các thanh dock, composer island, modal, sheet dùng **Liquid Glass** KHÔNG blur: lớp tint đục, specular highlight hairline border và đổ bóng mềm; tuyệt đối không dùng `BackdropFilter`/`ImageFilter.blur`).
   - **Tông màu Xcode Dark Pro & Phân tầng bề mặt (Surface Hierarchy)**:
     - Nền than chì sâu (`#141519`), phân tách rõ 3 lớp bề mặt: `surfaceContainerLowest/Low` (Window base & Sidebar) → `surfaceContainer` (Canvas & Editor) → `surfaceContainerHigh` (Cards & Floating Glass Island).
     - Accent xanh Studio Apple (`#4C8DFF`) sắc nét, tương phản cao trên nền tối (đáp ứng tiêu chuẩn WCAG AA tỷ lệ >= 4.5:1).
   - Sử dụng các token màu ngữ nghĩa từ `context.scheme` và `context.status`. Tuyệt đối không hardcode màu sắc cố định (như `Colors.white` hoặc `Colors.black`) cho nền hoặc văn bản để đảm bảo tương thích hoàn hảo giữa Light và Dark theme.
   - Khi hệ thống bật `highContrast`, tự động vô hiệu hóa độ trong suốt và chuyển sang các bề mặt đục (Opaque Surfaces) theo đúng khuyến nghị của Apple HIG.
3. **Quản lý Scroll Position trên `ListView(reverse: true)`**:
   - Lưu ý hệ tọa độ đảo ngược: `pixels = 0.0` là đáy (tin nhắn mới nhất), `pixels = maxScrollExtent` là đỉnh (tin nhắn cũ nhất).
   - Chỉ tự động cuộn xuống đáy (`_scrollToBottom`) khi người dùng đang ở gần đáy (`pixels < 120`). Không bao giờ tự động cuộn khi người dùng đang xem lịch sử phía trên hoặc đang nạp thêm dữ liệu cũ.

### 5.2. Quy chuẩn Mã nguồn Rust (`server/`)
1. **Kiểm tra Biên dịch & Định dạng**:
   ```bash
   cd server
   cargo check
   cargo fmt --check
   ```
2. **Xử lý Bất đồng bộ & I/O**:
   - Các thao tác đọc ghi file lớn hoặc quét SQLite nặng phải được bọc trong `tokio::task::spawn_blocking` để không làm nghẽn Event Loop của Axum server.
3. **Chuẩn hóa DTO Serialization**:
   - Mọi struct truyền nhận qua JSON đều phải có attribute `#[serde(rename_all = "camelCase")]` để đồng nhất với quy chuẩn camelCase của Flutter / Dart.

### 5.3. Quy tắc Build (mặc định chỉ Linux; build đầy đủ khi được yêu cầu)
> **QUY TẮC BẮT BUỘC CHO AGENT**:
> 1. **Mặc định, sau mỗi thay đổi `lib/` hoặc `server/`**: chỉ build **Linux Desktop Release** rồi khởi động lại app Linux (`make build-linux`). **Không** build APK, **không** build IPA macOS.
> 2. **Chỉ khi người dùng nói "build app"** mới build đủ cả ba bản:
>    - **Android APK Release**: `make build-apk` (copy ra `./muop-agent-release.apk`).
>    - **Linux Desktop Release**: `make build-linux` (tự restart app nếu đang mở).
>    - **iOS IPA (TrollStore)**: làm theo mục 8.8, chỉ khi SSH tới Mac được.
>    - Hoặc chạy một lệnh: `make build-all` (APK + Linux). IPA vẫn làm riêng theo mục 8.8.
> 3. **Khởi động lại app Linux**: `make build-linux` đã tự kill bản đang chạy và mở bản mới. Nếu cần làm tay: `pgrep -f muop_agent` → kill → `systemd-run --user ./build/linux/x64/release/bundle/muop_agent` (hoặc `make restart-linux`). Nếu app không chạy thì chỉ báo đường dẫn bản build.
> 4. Không tự build APK hay IPA khi người dùng chưa nói "build app", dù đã sửa Flutter.

---

## 6. DANH MỤC LỆNH VẬN HÀNH & PHÁT TRIỂN (COMMANDS CHEATSHEET)

### 6.1. Khởi chạy Môi trường Phát triển (Local Dev)
```bash
# Khởi chạy Rust Server trên cổng :8787 (với release mode để tối ưu tốc độ)
make server
# hoặc:
cd server && cargo run --release

# Khởi chạy ứng dụng Flutter trên Linux Desktop
make run
# hoặc:
flutter run -d linux
```

### 6.2. Biên dịch Bản Phát hành (Production Builds)
```bash
# Biên dịch binary Rust Server Release
make build-server
# Kết quả: server/target/release/muop-agent-server

# Mặc định sau khi sửa Flutter: chỉ Linux (tự restart app nếu đang mở)
make build-linux

# Chỉ khi người dùng nói "build app": APK + Linux
make build-all

# Hoặc biên dịch riêng lẻ:
# 1. Biên dịch Android APK Release (tự động copy ra thư mục gốc)
make build-apk
# Kết quả: ./muop-agent-release.apk

# 2. Biên dịch Linux Desktop Release & Tự động restart app nếu đang mở
make build-linux
# Kết quả: build/linux/x64/release/bundle/muop_agent
```

### 6.3. Kiểm tra Chất lượng Mã Nguồn (Quality Assurance)
```bash
# Kiểm tra toàn diện cả Flutter analyze và Rust cargo check
make analyze
```

### 6.4. Chạy Daemon Máy Chủ Nền (Background Daemon)
```bash
# Khởi chạy server nền không phụ thuộc terminal session
nohup /home/john/Documents/muop-ecosystem/muop-agent/server/target/release/muop-agent-server > /tmp/muop-agent-server.log 2>&1 &

# Kiểm tra trạng thái cổng 8787
lsof -i :8787
```

---

## 7. QUY TRÌNH PHỐI HỢP AGENT (AGENT WORKFLOW GUIDELINES)

1. **Khi chỉnh sửa API hoặc Socket.IO trên Rust Server**:
   - Cập nhật DTO trong `server/src/models.rs`.
   - Cập nhật logic trong `server/src/scanner.rs` hoặc `server/src/main.rs`.
   - Kiểm tra `cargo check`.
   - Biên dịch lại binary: `cargo build --release`.
   - Khởi động lại daemon trên cổng `:8787`.
   - Đồng bộ ngay lập tức Model và Service tương ứng trong Flutter (`lib/models/agent_core_models.dart`, `lib/services/brain_scanner_service.dart`).
2. **Khi chỉnh sửa Giao diện Flutter**:
   - Đảm bảo widget tương thích cả màn hình Desktop và Mobile (Responsive Layout).
   - Kiểm tra `flutter analyze` sạch lỗi 100%.
   - **Quy tắc Build**: mặc định chỉ build Linux (`make build-linux`, tự restart app). APK và IPA chỉ build khi người dùng nói "build app" (xem mục 5.3).
3. **Sau mỗi tác vụ chỉnh sửa (bắt buộc, áp dụng cho mọi thay đổi code)**:
   - **Nếu có sửa `server/`** (Rust): build lại server (`make build-server`) rồi khởi động lại daemon (`make restart-daemon`), sau đó xác nhận cổng `:8787` phản hồi.
   - **Nếu có sửa `lib/`** (Flutter UI): build Linux và restart app (`make build-linux`). Không build APK/IPA trừ khi người dùng nói "build app".
   - Nếu một tác vụ sửa cả hai phía thì thực hiện đủ cả hai nhánh trên (server restart daemon, Flutter build Linux).
   - Không kết thúc tác vụ khi chưa build/restart theo quy tắc này; nếu bước nào không thực hiện được thì phải nêu rõ trong báo cáo cuối.
   - **Chờ tiến trình nền (build, ssh, scp) đúng cách:** không đợi bằng `until ! pgrep -f '<chuỗi>'` với chính chuỗi đó. Chuỗi nằm trong dòng lệnh của vòng chờ nên `pgrep` luôn thấy chính nó và vòng lặp không bao giờ thoát (đã gặp khi chờ `make build-macos-app`). Cách đúng: (a) lưu PID lúc khởi chạy rồi `while kill -0 $PID`; hoặc (b) đọc log theo dòng đánh dấu (`PKG_BUILT_OK`, `make: ***`) và thoát khi thấy một trong hai; hoặc (c) dùng dạng `pgrep -f '[m]ake build-macos-app'`. Sau khi chạy vòng chờ phải kiểm tra kết quả thật (log, file đầu ra) chứ không tin là đã xong.

## 8. GHI CHÚ BÀN GIAO (TRẠNG THÁI HIỆN TẠI — cập nhật theo từng đợt chỉnh sửa)

> Mục này ghi các quyết định kiến trúc và việc còn dở để người/agent tiếp theo không phải đọc lại toàn bộ lịch sử. Khi thay đổi các phần dưới đây, cập nhật luôn mục này.

> **Cập nhật 2026-12-11:** hub agy, quota agy, model và quota Claude đã đổi theo giao thức của extension (mục 8.14).
> Các mô tả về hub chạy trong PTY, đọc token OAuth, gọi API quota trực tiếp và `GET /v1/models` trong các mục bên dưới đã lỗi thời.

### 8.0. Quy tắc luôn áp dụng (rút từ các mục chi tiết)
- **Không hardcode** đường dẫn tuyệt đối, tên user, IP (kể cả fallback `/home/john`). Công cụ ngoài dò bằng `infra::tools`/`which`; thiếu thì báo "Không tìm thấy `<tên>`", không đoán (8.6o).
- **Import Material** dùng `package:material_ui/material_ui.dart`, không dùng `package:flutter/material.dart` (8.6). Màu lấy từ `context.scheme`/`context.status`; kính **không blur** (8.13).
- **Animation lặp** dùng `ThrottledTicker`/`ThrottledSpinner`, tôn trọng `reduceMotionOf`; không thêm `CircularProgressIndicator()` không có `value` (8.5, mục 00).
- **Không polling**: Flutter chỉ WebSocket; dữ liệu đổi thì server phát sự kiện (mục 4.2).
- **Mọi lệnh agy của server** dùng chung `crate::chat::AGY_APP_DATA_ARG` (`--app_data_dir=antigravity`); không giữ guard của `*_slot()` trong scrutinee của `match`/`if let` (deadlock, 8.6l).
- **Mọi lệnh agy sandbox** đi qua `crate::agy_sandbox::wrap_command` hoặc `wrap_command_with_spec`, không tự gọi `bwrap` (8.31).
- **`make restart-daemon` ngắt** tiến trình `codex app-server` dùng chung và worker PM đang chạy; worker/sub-agent KHÔNG được restart daemon, PM tự restart ở bước cuối (8.21, 8.22). Tiến trình Claude của lượt hiện tại sống qua restart (`KillMode=process`).
- **Test cô lập** (`MUOP_ISOLATED=1`, cổng khác 8787/8788, HOME/TMPDIR trong thư mục tạm) khi cần chạy server thử; không đụng daemon thật (8.23).
- **Không ngắt tiến trình bằng timeout/kill** cho agy, claude hay tool đang được gọi; chỉ chờ chúng tự xong (trừ nút Dừng của người dùng, 8.6i).
- **API/giao thức đổi** thì cập nhật `docs/API.md` và client Flutter cùng lúc; kết quả kiểm chứng ghi rõ "đã kiểm chứng" vs "chưa kiểm chứng" trong mục chi tiết tương ứng.

### Mục lục chi tiết (mở đúng file khi cần)

**Chat & provider**

| Mục | Nội dung | Đọc khi | File |
| :--- | :--- | :--- | :--- |
| 8.1 | DB SQLite duy nhất, model theo conversation, địa chỉ server toàn cục (Riverpod) | đụng DB, lưu cấu hình, đổi IP server | `docs/handoff/8.1-sqlite-va-dia-chi-server.md` |
| 8.2 | Id model (`claude-cli:`/`agy:`/`codex:`), danh sách model động, chọn model + mức trên UI | đụng danh sách model hoặc model của conversation | `docs/handoff/8.2-provider-source-model.md` |
| 8.3 | `_applySnapshot`, stream đang chạy, chữ ký cache khối chat | đụng đồng bộ snapshot/stream ở dashboard | `docs/handoff/8.3-dong-bo-realtime-dashboard.md` |
| 8.4 | Ghi nhận file đổi (Edit/Write/Bash), file bị xóa | đụng `filesTouched` hoặc chip tệp thay đổi | `docs/handoff/8.4-thay-doi-file-filestouched.md` |
| 8.5 | Thẻ AI, composer, nút Dừng, quota Claude/agy, animation lặp (`ThrottledTicker`), module canvas | sửa giao diện chat, quota trên chat, animation | `docs/handoff/8.5-giao-dien-chat.md` |
| 8.6b | `contextTokens`, giới hạn context theo model, nguồn agy/Claude | đụng chip context trên chat | `docs/handoff/8.6b-cua-so-context-agy-claude.md` |
| 8.6c | Tự gửi lại khi rate limit, thẻ quyết định, cấu hình gửi lại, hẹn giờ gửi tin | đụng rate limit, retry, lịch hẹn giờ | `docs/handoff/8.6c-tu-gui-lai-rate-limit.md` |
| 8.6d | Lệnh `/compact` của agy lỗi `Malformed function call` | đụng `/compact` | `docs/handoff/8.6d-compact-cua-agy.md` |
| 8.6i | Nhận lại lượt chat sau restart (`running_turns`, `/proc`), dừng lượt, lượt agy bị cắt | đụng khôi phục lượt, restart daemon, nút Dừng | `docs/handoff/8.6i-nhan-lai-luot-sau-restart.md` |
| 8.6j | Khi nào lượt Claude là `running`/`interrupted`/`completed` | đụng trạng thái session Claude | `docs/handoff/8.6j-trang-thai-luot-claude-chua-xong.md` |
| 8.6k | Ảnh và tệp đính kèm: giới hạn, lưu trữ, prompt, lịch sử, Flutter | đụng đính kèm ảnh/tệp | `docs/handoff/8.6k-anh-va-tep-dinh-kem.md` |
| 8.6r | `GET /api/session/share`, bảng chia sẻ | đụng chia sẻ lịch sử conversation | `docs/handoff/8.6r-chia-se-lich-su.md` |
| 8.14 | Hub agy, kênh điều khiển Claude, tiến trình Claude sống nhiều lượt, chat agy qua hub (Cascade) | đụng giao thức agy/Claude, hub, tiến trình chat | `docs/handoff/8.14-giao-thuc-theo-extension.md` |
| 8.15 | Bước agy trùng/lùi `stepIndex`, `step_merge.dart` | đụng gộp bước hoặc phân trang theo `stepIndex` | `docs/handoff/8.15-buoc-trung-lui-chi-so-agy.md` |
| 8.16 | Gửi chèn (`steer`) và hàng đợi (`followUp`) khi lượt đang chạy | đụng gửi tin khi lượt đang chạy | `docs/handoff/8.16-hang-doi-tin-steer-followup.md` |
| 8.17 | Ghim conversation trong project (SQLite, API) | đụng ghim | `docs/handoff/8.17-ghim-conversation.md` |
| 8.19 | Đổi model khác provider (bàn giao), chuỗi conversation (`thread`) | đụng đổi model hoặc chuỗi conversation | `docs/handoff/8.19-doi-model-ban-giao-chuoi.md` |
| 8.20 | Toàn quyền tự duyệt tool, trần chờ, `ScheduleWakeup`, plan Claude | đụng quyền tool, treo stream, hẹn đánh thức | `docs/handoff/8.20-toan-quyen-va-diem-ket-stream.md` |
| 8.21 | Provider Codex (`codex app-server`): id model, lượt, quyền, đăng nhập, lịch sử rollout | đụng Codex | `docs/handoff/8.21-provider-codex.md` |
| 8.24 | Quota: chỉ đọc DB, ghi theo lịch và theo lượt, chu kỳ 30s/60s | đụng quota Claude/agy/Codex | `docs/handoff/8.24-quota-doc-db-ghi-theo-luot.md` |
| 8.28 | Giao thức room `conversation:*`, `clientMessageId`, test live + Dart, lỗi còn lại | đụng đồng bộ ChatView, gửi tin, cursor | `docs/handoff/8.28-kiem-thu-giao-thuc-chatview.md` |
| 8.29 | `/api/session/context`: phân rã token, `sources`/`hints`, giao diện | đụng cửa sổ ngữ cảnh | `docs/handoff/8.29-cua-so-ngu-canh.md` |
| 8.38 | Provider opencode (`opencode serve`): giao thức, chat, lịch sử, MCP, API cấu hình `opencode.json`, trạng thái kiểm chứng | đụng opencode | `docs/handoff/8.38-provider-opencode.md` |

**Tài khoản & CLI**

| Mục | Nội dung | Đọc khi | File |
| :--- | :--- | :--- | :--- |
| 8.6l | Đăng nhập/đăng xuất agy, hai hub agy, ACP, kẹt `verifying`, deadlock `*_slot()` | đụng đăng nhập agy, hub, email/quota agy | `docs/handoff/8.6l-dang-nhap-agy-hub.md` |
| 8.6m | Wizard Khởi tạo, cài tool, apt/brew, thư mục project, "Máy này" | đụng wizard, cài tool, thư mục project | `docs/handoff/8.6m-khoi-tao-server-setup.md` |
| 8.31 | Agy trong sandbox bwrap theo tài khoản: HOME riêng, hub và scanner theo tài khoản | đụng tài khoản sandbox, bwrap, hub theo tài khoản | `docs/handoff/8.31-agy-sandbox-bwrap.md` |
| 8.32 | Sandbox Claude/Codex theo tài khoản, auth, app-server, scanner, PM, bot và Flutter | đụng tài khoản Claude/Codex sandbox | `docs/handoff/8.32-cli-sandbox-claude-codex.md` |

**Bots**

| Mục | Nội dung | Đọc khi | File |
| :--- | :--- | :--- | :--- |
| 8.18 | Zalo Bot: webhook, quyền theo user, lệnh `/dir /s /l /m`, nhận lại lượt sau restart | đụng Zalo Bot | `docs/handoff/8.18-zalo-bot.md` |
| 8.18b | Telegram Bot: nút inline, tin tạm, câu hỏi AI, ảnh, quota dưới `@model`, lệnh slash | đụng Telegram Bot | `docs/handoff/8.18b-telegram-bot.md` |

**MCP & PM**

| Mục | Nội dung | Đọc khi | File |
| :--- | :--- | :--- | :--- |
| 8.6u | MCP `muop-agent`, job `verify_*`, đăng ký MCP khi khởi động | đụng MCP hoặc job kiểm tra | `docs/handoff/8.6u-mcp-muop-agent-verify.md` |
| 8.6v | Ngân sách delta/bàn giao, mốc đồng bộ, link chi tiết | đụng delta khi đổi provider | `docs/handoff/8.6v-delta-va-ban-giao.md` |
| 8.22 | PM mode: sự kiện, ack, slot, quota tối thiểu, sửa plan chờ duyệt, tester `test_failed`, khóa chat, đổi điều phối viên | đụng PM mode, sub-agent, kế hoạch | `docs/handoff/8.22-pm-mode-theo-su-kien.md` |
| 8.23 | Server cô lập `MUOP_ISOLATED=1`, CLI giả, 34 kịch bản live, cách chạy | viết/chạy test PM hoặc test cô lập | `docs/handoff/8.23-test-pm-mode-co-lap.md` |

**Hạ tầng**

| Mục | Nội dung | Đọc khi | File |
| :--- | :--- | :--- | :--- |
| 8.6 | Flutter 3.50.1, import `material_ui`, theme Apple/Xcode, các nợ đã biết | sửa theme, import Material, nâng Flutter | `docs/handoff/8.6-no-ky-thuat.md` |
| 8.6e | Máy SSH đã lưu, terminal PTY, mật khẩu/sudo theo yêu cầu, SFTP | đụng SSH, terminal, SFTP | `docs/handoff/8.6e-may-ssh-terminal-sftp.md` |
| 8.6f | Phiên Docker (ControlMaster), xem log, bố cục panel desktop | đụng màn Docker hoặc panel bên phải | `docs/handoff/8.6f-docker-qua-ssh.md` |
| 8.6g | LSP (gopls/dart/rust-analyzer), tô màu cú pháp, hover, tham chiếu | đụng trình xem code/LSP | `docs/handoff/8.6g-lsp-go-dart-rust.md` |
| 8.6h | Icon tray (ksni), chờ giao diện trước khi đăng ký, icon trong deb | đụng tray Linux | `docs/handoff/8.6h-system-tray-server.md` |
| 8.6n | `make deb`/`deb-server`, cài bằng curl, tray không có UI | đụng đóng gói Linux | `docs/handoff/8.6n-dong-goi-deb.md` |
| 8.6o | Không hardcode đường dẫn/user/IP; dò công cụ bằng `infra::tools` | thêm lệnh ngoài hoặc đường dẫn (QUY TẮC LUÔN ÁP DỤNG) | `docs/handoff/8.6o-duong-dan-cong-cu.md` |
| 8.6p | `explore:watch`, watcher `notify`, room theo thư mục | đụng cây explorer | `docs/handoff/8.6p-theo-doi-thu-muc-explorer.md` |
| 8.6q | Server trên macOS: quay màn hình, menu bar, gói `.pkg`, ký, LaunchAgent | đụng macOS, `.pkg` | `docs/handoff/8.6q-server-tren-macos.md` |
| 8.6s | Chỉ mục SQLite tăng dần cho transcript agy/Claude, cache, `malloc_trim` | đụng scanner, hiệu năng/bộ nhớ server | `docs/handoff/8.6s-bo-nho-server-chi-muc.md` |
| 8.6t | Màn Tiến trình: đo CPU/RAM theo nhân, kill, sudo | đụng màn Tiến trình | `docs/handoff/8.6t-task-manager-tien-trinh.md` |
| 8.7 | Skill `apple-design`, `design-uiux` | thiết kế chuyển động/giao diện | `docs/handoff/8.7-skill-lien-quan.md` |
| 8.8 | Quy trình build IPA TrollStore trên Mac | người dùng nói "build app" và cần IPA | `docs/handoff/8.8-build-ipa-tren-mac.md` |
| 8.11 | `make build-web`, bản web cổng 8788, `package:http`, localStorage | đụng bản web | `docs/handoff/8.11-ban-web-8788.md` |
| 8.12 | Quay màn hình: khung JPEG qua HTTP long-poll (thay RTSP) | đụng quay màn hình | `docs/handoff/8.12-man-hinh-may-chu-jpeg.md` |
| 8.13 | Liquid Glass không blur, `LiquidGlassContainer` | đụng bề mặt kính | `docs/handoff/8.13-liquid-glass-thuan-flutter.md` |
| 8.25 | 11 tool `desk_*` (AT-SPI), chính sách chuột, chế độ Hybrid | đụng điều khiển desktop/chuột | `docs/handoff/8.25-desk-dieu-khien-desktop.md` |
| 8.26 | Quay riêng cửa sổ app (GNOME extension, macOS helper), bố cục màn Màn hình | đụng quay cửa sổ, màn Màn hình | `docs/handoff/8.26-quay-rieng-mot-cua-so.md` |
| 8.27 | macOS: click qua AXPress, `desk_launch/open`, `axOnly`, đăng ký MCP theo nền tảng | đụng điều khiển chuột/phím macOS | `docs/handoff/8.27-mac-click-ax-launch-open.md` |
| 8.30 | OTA: manifest ký Ed25519, tải, `apply.sh`, rollback, phát hành | đụng cập nhật OTA, publish-web | `docs/handoff/8.30-cap-nhat-ota.md` |
| 8.33 | Explore workbench, API tệp và chia đôi với chat | đụng Explore, soạn/tạo/xóa file, tỉ lệ chat khi mở Explore | `docs/handoff/8.33-explore-workbench.md` |
| 8.34 | Văn phòng 2.5D của sơ đồ PM: cấp bậc theo công việc, hoạt cảnh nhận việc/giao việc/QC | đụng chế độ Văn phòng của PmPlanMapScreen | docs/handoff/8.34-van-phong-so-do-pm.md |
| 8.35 | Đánh thức máy từ xa: WoL, khôi phục stream sau resume, nhập PIN | đụng wake, resume, màn khóa | docs/handoff/8.35-danh-thuc-may-tu-xa.md |
| 8.36 | Hiệu năng Văn phòng: nướng nền bitmap, điều tiết chất lượng theo khung hình, Chế độ nhẹ, cách đo | đụng hiệu năng Văn phòng hoặc cần đo trên máy yếu | docs/handoff/8.36-hieu-nang-van-phong.md |
| 8.37 | TinyASR nhận dạng giọng nói: Rust engine, thu âm Linux/mobile, nút micro trong chatbox | đụng giọng nói, micro, TinyASR | `docs/handoff/8.37-tinyasr-giong-noi.md` |

**Khác**

| Mục | Nội dung | Đọc khi | File |
| :--- | :--- | :--- | :--- |
| 4.4 | Sơ đồ Agent map, lane subagent, trạng thái running/completed | đụng `AgentMapScreen` hoặc lane subagent | `docs/handoff/4.4-agent-map.md` |
| 4.6 | Duyệt kế hoạch agy (artifact) và plan Claude (`ExitPlanMode`), vị trí banner | đụng duyệt plan | `docs/handoff/4.6-phe-duyet-ke-hoach.md` |
| 3 | Cây thư mục cũ (đã lỗi thời, giữ để tham khảo) | cần so với bố cục cũ | `docs/handoff/3-cau-truc-kho-cu.md` |
