# Ghi chú phát hành Mướp Agents 1.1.29 (build 29)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.29:
• Tài khoản agy trong sandbox hiện như các mục "Agy · <tên>" trong menu model (Linux).
• Cập nhật ứng dụng trên điện thoại được tách thành mục riêng.
• Thẻ câu hỏi của AI vẫn trả lời được khi kế hoạch PM đang chạy.
</vi-VN>

<en-US>
Version 1.1.29:
• Sandboxed agy accounts now appear as "Agy · <name>" entries in the model menu (Linux).
• In-app update on mobile now has its own section.
• AI question cards can still be answered while a PM plan is running.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Mới
- **Tài khoản agy sandbox thành CLI riêng**: mỗi tài khoản bwrap là một mục "Agy · <tên>" trong menu model (`3474e1d`, Linux).

### Cải thiện
- Mục cập nhật máy chủ trên điện thoại được tách thành màn hình riêng (`94bad9d`).
- Bộ chọn tài khoản agy được chuyển khỏi khung nhập (`3d73a53`).

### Sửa
- Thẻ câu hỏi của AI không bị khóa theo kế hoạch PM đang chạy; máy chủ vẫn nhận câu trả lời (`3d73a53`).

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: tài khoản agy sandbox với tài khoản thật; cập nhật OTA trên điện thoại; thẻ câu hỏi AI với lượt PM thật.
