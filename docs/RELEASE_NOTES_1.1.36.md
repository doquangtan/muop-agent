# Ghi chú phát hành Mướp Agents 1.1.36 (build 36)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.36:
• Xem ảnh đính kèm trong chat bằng thư viện ảnh.
• Sơ đồ agent hiển thị làn lượt chat rõ ràng hơn.
• Cải thiện khung nhập tin nhắn và phần hỏi đáp của AI.
</vi-VN>

<en-US>
Version 1.1.36:
• View chat attachments in an image gallery.
• The agent map shows turn lanes more clearly.
• Improved the message composer and AI question steps.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Mới
- **Thư viện ảnh đính kèm trong chat** (`lib/features/chat/presentation/chat_image_gallery_dialog.dart`, thumbnail trong `chat_image_thumbs.dart`).

### Cải thiện
- Làn lượt trong sơ đồ agent (`lib/features/agent_map/domain/turn_lanes.dart`).
- Khung nhập và dock của chat canvas (`composer.dart`, `dock.dart`, `blocks.dart`, `canvas_models.dart`).
- Mở khóa màn hình và tổng quan bảng điều khiển được chỉnh lại nhỏ.

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: thư viện ảnh trên thiết bị thật và trên Linux; làn lượt với nhiều sub-agent; khung nhập trên màn hình hẹp; cài thật `.deb`/`.pkg` và cập nhật OTA.
