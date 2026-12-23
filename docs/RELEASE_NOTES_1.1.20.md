# Ghi chú phát hành Mướp Agents 1.1.20 (build 20)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.20:
• Đính kèm tệp (PDF, txt, zip...) vào tin nhắn bằng cách kéo thả hoặc dán; tối đa 10 đính kèm, mỗi tệp 20 MB.
• PM Mode: đặt trần quota 5 giờ cho điều phối viên, để các tác vụ con cùng CLI không làm cạn quota giữa chừng.
• Hiện quota tuần và 5 giờ của CLI gọn hơn ngay trên thanh model.
• Codex: hiển thị lại ảnh trong lịch sử chat.
• Bảng đổi điều phối viên PM mới và thanh chip trong chat được thống nhất.
</vi-VN>

<en-US>
Version 1.1.20:
• Attach files (PDF, txt, zip...) to messages by drag-and-drop or paste; up to 10 attachments, 20 MB each.
• PM Mode: set a 5-hour quota ceiling for the coordinator so sub-agents on the same CLI don't run it dry mid-plan.
• Weekly and 5-hour CLI quotas are shown more compactly on the model bar.
• Codex: chat images show up again in history.
• New PM coordinator switch sheet, and unified chips in chat.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Mới
- **Đính kèm tệp**: ngoài ảnh, có thể đính kèm tệp không phải ảnh (PDF, txt, zip...) bằng kéo thả hoặc dán từ trình quản lý tệp. Tối đa 10 đính kèm mỗi tin, trong đó tối đa 6 ảnh; mỗi tệp tối đa 20 MB. Model đọc tệp bằng công cụ đọc file của chính CLI đang chạy.
- **PM Mode**:
  - Trần quota 5 giờ cho điều phối viên (cài đặt, mặc định tắt). Khi quota 5 giờ của CLI điều phối đã dùng tới trần, các model cùng CLI không được giao việc mới; model khác CLI vẫn chạy.
  - Công cụ MCP `delegate_quota` để model xem quota từng CLI và cân bằng tải giữa các CLI trước khi giao việc.
  - Thẻ quyết định gọn hơn; bảng đổi điều phối viên mới.
- **Quota CLI**: hiển thị quota tuần và 5 giờ của Claude và agy gọn hơn ngay trên thanh model.

### Cải thiện
- Codex: ảnh trong lịch sử chat hiển thị lại.
- Thống nhất chip trong chat (thanh model, token, trạng thái) giữa các màn hình.

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: đính kèm trên macOS, Android, iOS và web; đính kèm qua cầu nối tới máy phụ thật; agy và Codex đọc tệp thật; trần quota với agy và Codex thật; đổi điều phối viên sang provider khác (agy, Codex) và giao diện mới chỉ có unit test. Chi tiết trong `AGENTS.md` mục 8.6k và 8.23.
