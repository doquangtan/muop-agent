# Ghi chú phát hành Mướp Agents 1.1.38 (build 38)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.38:
• Nhập tin nhắn bằng giọng nói trong khung chat (nhận dạng ngay trên máy chủ).
• Màn tổng quan quota của các tài khoản AI.
• Cải thiện tính năng PM trong chat và đọc lịch sử Codex.
</vi-VN>

<en-US>
Version 1.1.38:
• Voice input in the chat composer, recognized on the server.
• Quota overview screen for AI accounts.
• Improved PM mode in chat and Codex history reading.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Mới
- **Nhập giọng nói (TinyASR)** trong khung chat: engine nhận dạng trên máy chủ (`server/src/asr/`, `api/asr.rs`), giao diện trong `lib/features/asr/`, thu âm Linux (`linux/runner/audio_capture.cc`), mobile qua plugin `record` (mục 8.37).
- **Tổng quan quota** (`lib/features/quota/`, `api/quota.rs`).

### Cải thiện
- Chế độ PM trong chat và các thành phần canvas (`pm_plans.dart`, `task_panel.dart`, `composer.dart`).
- Đọc rollout Codex và ước tính ngữ cảnh (`scanner/codex_rollout.rs`, `context_usage/`).

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: nhận dạng giọng nói trên thiết bị thật và trên mobile; thu âm Linux trên nhiều thiết bị; quyền micro trên Android và iOS; màn quota với tài khoản thật; cài thật `.deb`/`.pkg` và cập nhật OTA.
