# Ghi chú phát hành Mướp Agents 1.1.21 (build 21)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.21:
• Terminal SSH: ô nhập mật khẩu sudo/SSH ngay trên thanh lệnh; nút Chạy mở đúng thư mục project.
• Tải xuống từ máy chủ: có hàng đợi tải, xem tiến trình từng tệp và mở tệp đã tải.
• Android: mở đúng tệp đã tải (APK, PDF...) thay vì báo không tìm thấy ứng dụng.
• Tinh chỉnh thanh chọn model và khối tác vụ trong chat.
</vi-VN>

<en-US>
Version 1.1.21:
• SSH terminal: sudo/SSH password bar inline on the command bar; Run opens in the project folder.
• Server downloads: download queue with per-file progress, and open downloaded files.
• Android: downloaded files (APK, PDF...) open with the correct app.
• Refined model picker and task panel in chat.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Mới
- **Terminal SSH / macOS & Linux**: khi lệnh hỏi mật khẩu sudo hoặc SSH, thanh nhập mật khẩu hiện ngay trong terminal. Nút Chạy đặt đúng thư mục project.
- **Hàng đợi tải xuống**: tải nhiều tệp từ máy chủ cùng lúc, mỗi tệp có tiến trình riêng và có thể mở ngay sau khi tải xong.

### Sửa
- **Android**: tệp đã tải có MIME đúng (APK, PDF...), nên mở được bằng ứng dụng phù hợp.

### Cải thiện
- Thanh chọn model và khối tác vụ trong chat được chỉnh lại bố cục.

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: hàng đợi tải xuống và mật khẩu sudo trên Android/iOS; mật khẩu sudo với sudo thật trên máy có nhiều người dùng.
