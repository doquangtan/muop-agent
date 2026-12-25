# Ghi chú phát hành Mướp Agents 1.1.25 (build 25)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.25:
• Lịch sử chat và tệp Codex được đọc chính xác hơn khi mở lại conversation.
• Cửa sổ ngữ cảnh ước tính sát hơn với nội dung thực tế.
• Cải thiện cập nhật máy chủ và đóng gói bản cài đặt.
</vi-VN>

<en-US>
Version 1.1.25:
• Chat history and Codex session files are read more accurately when a conversation reopens.
• The context window estimate is closer to the real content.
• Improved server update and installer packaging.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Cải thiện
- Đọc lịch sử transcript (Claude, agy) và rollout Codex chính xác hơn khi mở lại conversation.
- Ước tính thành phần cửa sổ ngữ cảnh cho agy và Codex sát với nội dung thực tế hơn.
- Cập nhật máy chủ trong ứng dụng (OTA) và script đóng gói deb/pkg được chỉnh sửa.

### Kiểm thử
- Bổ sung và cập nhật test cho cửa sổ ngữ cảnh, tải xuống, PM mode, SFTP và cập nhật.

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: đọc lịch sử trên một conversation lớn thật; cài thật `.deb`/`.pkg` và cập nhật OTA trên máy thật.
