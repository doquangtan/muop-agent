# Ghi chú phát hành Mướp Agents 1.1.23 (build 23)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.23:
• Kiểm tra và cài bản cập nhật máy chủ ngay trong ứng dụng, có tiến trình và tự khôi phục nếu lỗi.
• PM Mode: ghi chú từng bước trong kế hoạch chờ duyệt rồi yêu cầu điều phối viên sửa lại, không phải làm lại từ đầu.
• PM Mode: khi tester báo lỗi, kèm khuyến nghị sửa để điều phối viên giao việc sửa và kiểm tra lại.
• Ngưỡng quota cho điều phối viên đổi cách tính: đặt mức quota 5 giờ còn lại tối thiểu.
</vi-VN>

<en-US>
Version 1.1.23:
• Check and install server updates from inside the app, with progress and automatic rollback on failure.
• PM Mode: add notes to each step of a plan awaiting approval, then ask the coordinator to revise it instead of starting over.
• PM Mode: when a tester reports a failure, it includes fix recommendations so the coordinator can assign a fix and re-test.
• The coordinator quota ceiling now sets the minimum 5-hour quota left (not the amount used).
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Mới
- **Cập nhật máy chủ trong ứng dụng (OTA)**:
  - Ứng dụng kiểm tra manifest đã ký (Ed25519) trên máy chủ phát hành, chỉ tải và cài khi chữ ký và SHA-256 khớp.
  - Tự dò gói đã cài (`muop-agent-server`, `muop-agent-ui` trên Linux; `vn.muop.agents.server`, `vn.muop.agents.ui` trên macOS), tải kèm tiến trình.
  - Cài đặt chạy tách rời khỏi máy chủ. Nếu máy cần mật khẩu `sudo`, ứng dụng hỏi mật khẩu và không lưu nếu không được chọn.
  - Sau khi cài, máy chủ tự kiểm tra sức khỏe. Lỗi thì tự quay về bản cũ đã giữ.
  - Vị trí: Cài đặt → Máy chủ, và thanh thông báo dưới sidebar.
- **PM Mode**:
  - Ghi chú theo từng bước trong kế hoạch chờ duyệt, kèm yêu cầu sửa chung. Điều phối viên sửa kế hoạch tại chỗ và trả lời từng ghi chú. Kế hoạch vẫn chờ bạn duyệt; không tạo kế hoạch mới.
  - Tester báo lỗi kèm khuyến nghị (file, hướng sửa, loại worker nên giao). Điều phối viên tạo việc sửa rồi giao lại kiểm tra; worker tester không được sửa mã nguồn sản xuất.
- **Ngưỡng quota điều phối viên**: đổi thành "quota 5 giờ còn lại tối thiểu". Worker cùng CLI với điều phối viên bị chặn khi còn lại dưới mức này.

### Cải thiện
- Khi worker không khởi chạy được vì quota dưới mức tối thiểu, kế hoạch không tự đổi model mà báo lỗi để điều phối viên quyết định (đổi CLI, bỏ qua, thay thế).

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: cài thật gói `.deb`/`.pkg` bằng quyền sudo/admin và rollback trên máy thật; tải cập nhật qua HTTPS trên VPS công khai; giao diện cập nhật bằng thao tác thật; ghi chú sửa kế hoạch và tester với model thật (chỉ kiểm chứng bằng CLI giả).
