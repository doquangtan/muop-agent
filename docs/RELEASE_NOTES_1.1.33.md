# Ghi chú phát hành Mướp Agents 1.1.33 (build 33)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.33:
• Thêm nút khởi động lại máy chủ trong Cài đặt.
• Đặt tên cuộc trò chuyện bằng hộp thoại riêng.
• Sửa sandbox CLI theo tài khoản cho Claude và Codex.
</vi-VN>

<en-US>
Version 1.1.33:
• Added a server restart button in Settings.
• Conversation titles can be set in a dedicated dialog.
• Fixed per-account CLI sandboxes for Claude and Codex.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Mới
- **Khởi động lại máy chủ từ Cài đặt** (`lib/features/settings/presentation/server_restart_button.dart`, `lib/features/connection/data/server_restart.dart`).
- **Hộp thoại đặt tên cuộc trò chuyện** (`lib/features/sessions/presentation/conversation_title_dialog.dart`).

### Sửa
- Sandbox CLI theo tài khoản cho Claude và Codex: bọc lệnh, seed cấu hình (`server/src/cli_sandbox/`), bwrap của agy sandbox.
- Quét transcript và tóm tắt phiên (`server/src/scanner/`), API phiên, API wake, cổng màn hình (`screen/input.rs`, `screen/portal.rs`).

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: khởi động lại máy chủ từ app trên máy thật; đặt tên cuộc trò chuyện trên mobile; lượt Claude và Codex thật qua sandbox theo tài khoản; cài thật `.deb`/`.pkg` và cập nhật OTA.
