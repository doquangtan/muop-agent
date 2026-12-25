> Tách nguyên văn từ [AGENTS.md](../../AGENTS.md) mục 3. Số mục giữ nguyên để các tham chiếu "mục 3" trong code và tài liệu vẫn đúng.

## 3. CẤU TRÚC KHO LƯU TRỮ (REPOSITORY DIRECTORY LAYOUT)

```tree
muop-agent/
├── Makefile                        # Tự động hóa build, test, run cho cả Rust và Flutter
├── README.md                       # Tài liệu hướng dẫn sử dụng nhanh
├── pubspec.yaml / pubspec.lock     # Khai báo dependency Flutter
├── analysis_options.yaml           # Bộ quy tắc lint tĩnh cho Flutter (flutter_lints)
├── run-linux.sh                    # Script khởi chạy nhanh giao diện Linux
├── muop-agent-release.apk          # Bản cài đặt Android APK Release chính thức
│
├── server/                         # Máy chủ Rust Backend (Axum + Socket.IO)
│   ├── Cargo.toml / Cargo.lock     # Cấu hình package & dependencies Rust
│   └── src/
│       ├── main.rs                 # Entrypoint Axum, Router REST, Socket.IO event handlers, CORS
│       ├── scanner.rs              # Quét SQLite, phân tích transcript.jsonl, phân trang steps, subagents
│       ├── chat.rs                 # Quản trị tiến trình `agy cli` (-p prompt, --conversation id, stop turn)
│       ├── desktop/                # Điều khiển desktop Linux theo ngữ nghĩa (atspi, shell, policy, ledger, refs; mục 8.25)
│       ├── codex/                  # Client `codex app-server` (JSON-RPC: process, rpc, mod) — provider codex-cli (mục 8.21)
│       ├── codex_auth/             # Đăng nhập ChatGPT/Codex: account/read, login/start, logout (mục 8.21)
│       ├── api/codex.rs            # REST `/api/codex/auth/*`
│       ├── chat/codex_session.rs   # Lượt Codex: thread/start|resume, turn/start|steer|interrupt, quyền, câu hỏi
│       ├── scanner/codex_rollout.rs # Lịch sử Codex đọc từ `~/.codex/sessions/**/rollout-*.jsonl`
│       └── models.rs               # Định nghĩa các struct DTO JSON (ConversationSession, AgentStep...)
│
├── lib/                            # Giao diện Pure Flutter Client
│   ├── main.dart                   # Entrypoint MaterialApp, chuyển đổi Dark/Light mode
│   │
│   ├── models/
│   │   ├── agent_core_models.dart  # Data models (Session, Step, ToolCall, SubagentLane, Quota, Page)
│   │   └── agent_models.dart       # UI Extensions: Icons, Colors, trạng thái hiển thị
│   │
│   ├── services/
│   │   └── brain_scanner_service.dart # Singleton Service: Quản lý Socket.IO, Snapshot stream, REST calls
│   │
│   ├── features/codex_auth/        # Đăng nhập/đăng xuất Codex: `CodexAuthSection`, repository (mục 8.21)
│   ├── features/chat/domain/model_groups.dart # Nhóm model và mức suy luận, gồm nhóm `codex:*` (none…xhigh)
│   │
│   └── ui/
│       ├── dashboard_screen.dart   # Màn hình chính (Sidebar danh sách Session, Project, Model Quotas)
│       ├── parallel_agent_flow_screen.dart # Màn hình sơ đồ trực quan hóa luồng chạy song song Parallel Agents
│       └── widgets/
│           ├── chat_canvas_view.dart      # Canvas chat thời gian thực, tasks running, cuộn phân trang
│           └── server_file_browser_sheet.dart # Modal duyệt file, đọc code & xem git diff trên máy chủ
│
├── android/                        # Dự án Android Runner (Gradle, NDK, Manifest)
├── linux/                          # Dự án Linux Desktop Runner (C++ CMake entrypoint)
└── docs/EXTENSION_PARITY_PLAN.md   # So sánh giao thức với extension (Claude, Antigravity, Codex) và trạng thái kiểm chứng
```

---
