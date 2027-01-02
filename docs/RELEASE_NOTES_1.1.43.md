# Ghi chú phát hành Mướp Agents 1.1.43 (build 43)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.43:
• Lệnh CLI như /compact được gửi đúng đầu tin, không kèm ngữ cảnh PM.
• Sửa ngữ cảnh bàn giao: tin thường kế tiếp vẫn nhận phần cập nhật còn thiếu.
• Cải thiện bố cục màn hình tổng quan.
</vi-VN>

<en-US>
Version 1.1.43:
• CLI commands such as /compact are sent first, without PM context.
• Handoff context fix: the next normal message still receives missing updates.
• Dashboard layout improvements.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Sửa
- Lệnh đi thẳng tới CLI (ví dụ `/compact`) đứng đầu tin, không kèm khối ngữ cảnh PM hay delta bàn giao; mốc đồng bộ giữ nguyên để tin thường kế tiếp vẫn nhận delta (`server/src/chat/handoff.rs`, `chat/mod.rs`, `delegation/mod.rs`).

### Cải thiện
- Bố cục màn hình tổng quan (`lib/features/dashboard/presentation/dashboard_screen.dart`).
- Bổ sung kiểm thử tích hợp khung chat (`test/chat_view_integration_test.dart`).

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: lệnh `/compact` trên agy và Claude thật; ngữ cảnh bàn giao trong cuộc trò chuyện dài; bố cục tổng quan trên màn hình hẹp; cài thật `.deb`/`.pkg` và cập nhật OTA.
