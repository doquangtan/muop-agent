# Ghi chú phát hành Mướp Agents 1.1.31 (build 31)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.31:
• Viết lại cách hiển thị markdown trong khung chat, gồm tiêu đề, danh sách, code và bảng.
• Liên kết và định dạng trong câu trả lời của AI được hiển thị nhất quán hơn.
</vi-VN>

<en-US>
Version 1.1.31:
• Rewritten markdown rendering in the chat, including headings, lists, code and tables.
• Links and formatting in AI replies are displayed more consistently.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Cải thiện
- Hiển thị markdown trong khung chat được viết lại bằng `flutter_markdown_plus` (`lib/core/widgets/app_markdown_view.dart`, `complete_markdown_doc_view.dart`, khung canvas chat). Gồm tiêu đề, cảnh báo, checkbox, khối code, liên kết, in đậm, in nghiêng và bảng.

### Kiểm thử
- `flutter analyze`: không có lỗi.
- `test/markdown_table_test.dart`: 4/4 test đạt.

### Gói phát hành
Android `.aab` (Google Play, kênh alpha).

> Chưa kiểm chứng: hiển thị markdown trên thiết bị thật và trên Linux desktop; các thay đổi này chưa được commit lúc build.

### Explore

- Duyệt cây thư mục, mở nhiều tab và chỉnh sửa tệp văn bản với tô màu cú pháp, tìm kiếm và thay thế.
- Tạo, đổi tên và xóa tệp hoặc thư mục ngay trong cây. Khi tệp đã thay đổi trên máy chủ, Explore giữ bản đang soạn để bạn chọn cách xử lý.
- Trên desktop, Explore mở bên trái và chat thu sang phải, với tỉ lệ mặc định 70/30. Có thể kéo thanh chia để chỉnh và lưu tỉ lệ.
