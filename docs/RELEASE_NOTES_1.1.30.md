# Ghi chú phát hành Mướp Agents 1.1.30 (build 30)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.30:
• Thêm sandbox CLI theo tài khoản cho Claude và Codex.
• Gỡ bỏ chế độ cầu nối hai máy.
• Cập nhật giao diện chọn model và các thao tác của lượt chat.
</vi-VN>

<en-US>
Version 1.1.30:
• Added per-account CLI sandboxes for Claude and Codex.
• Removed the two-machine bridge mode.
• Updated the model picker and chat turn actions.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Mới
- **Sandbox CLI theo tài khoản cho Claude và Codex**: mỗi tài khoản có cấu hình sandbox riêng (`server/src/cli_sandbox/`, `server/src/api/cli_sandbox.rs`), kèm mục chọn trong menu model trên Flutter.

### Thay đổi
- **Gỡ bỏ cầu nối hai máy** (`fcbf981`): xóa toàn bộ phần liên quan đến chế độ bridge giữa hai máy.
- Thao tác của lượt chat (`turn_action_presenter`, `turn_actions_view`) và màn tài khoản dùng chung (`accounts_common`) được tách lại.

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: sandbox theo tài khoản cho Claude và Codex chưa chạy lượt thật trên máy thật (chỉ có test tự động và kịch bản parity); cài đặt `.deb`/`.pkg` và cập nhật OTA trên máy thật; sau khi gỡ cầu nối hai máy chưa kiểm tra lại toàn bộ luồng cũ.
