# Ghi chú phát hành Mướp Agents 1.1.24 (build 24)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.24:
• Cải thiện chức năng cập nhật máy chủ trong ứng dụng.
• Sửa lỗi đóng gói bản cài đặt, giúp các bản phát hành ổn định hơn.
• Cập nhật tài liệu nội bộ.
</vi-VN>

<en-US>
Version 1.1.24:
• Improved in-app server update.
• Fixed packaging of the installers, for more stable releases.
• Internal documentation updates.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Cải thiện
- Chức năng cập nhật máy chủ trong ứng dụng (OTA) có chỉnh sửa ở API cập nhật.

### Sửa
- Đóng gói: bản build macOS không còn lỗi thiếu thư mục cài đặt cập nhật khi biên dịch máy chủ trên Mac.

### Tài liệu
- Tách tài liệu chi tiết các hệ con thành các file trong `docs/handoff/`, giữ `AGENTS.md` gọn hơn.

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: cài thật gói `.deb`/`.pkg` và cập nhật OTA trên máy thật.
