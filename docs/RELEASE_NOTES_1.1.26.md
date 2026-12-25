# Ghi chú phát hành Mướp Agents 1.1.26 (build 26)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.26:
• Sửa cập nhật máy chủ trong ứng dụng: trạng thái cài đặt được làm mới đúng hơn.
• Sau khi cập nhật, máy chủ không còn báo thành công từ lần cài cũ.
• Sửa khởi động lại giao diện Linux sau khi cập nhật.
</vi-VN>

<en-US>
Version 1.1.26:
• Fixed in-app server update: install status now refreshes correctly.
• After an update, the server no longer reports success from an earlier install.
• Fixed restarting the Linux app after an update.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Sửa
- Cập nhật máy chủ trong ứng dụng (OTA): làm mới trạng thái các gói đã cài (dpkg), từ chối kết quả "thành công" của lần cài trước, và khởi động lại giao diện Linux sau khi cập nhật (`11fa68e`).

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: cài thật `.deb`/`.pkg` và cập nhật OTA trên máy thật.
