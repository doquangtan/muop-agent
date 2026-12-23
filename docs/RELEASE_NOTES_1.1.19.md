# Ghi chú phát hành Mướp Agents 1.1.19 (build 19)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.19:
• Gửi tin nhắn ổn định hơn: tin gửi lỗi được thử lại đúng một lần, không bị gửi trùng.
• PM Mode: khóa khung chat khi kế hoạch đang chạy, cho phép đổi điều phối viên giữa chừng.
• Điều khiển máy tính từ xa qua MCP theo chính sách quyền, hỗ trợ chụp từng cửa sổ.
• Chọn nhóm công cụ MCP ngay trong chat.
• Cải thiện giao diện chat, sơ đồ PM và nhiều lỗi nhỏ.
</vi-VN>

<en-US>
Version 1.1.19:
• More reliable sending: failed messages are retried once and never duplicated.
• PM Mode: chat is locked while a plan runs, and you can switch the coordinator mid-plan.
• Remote desktop control via MCP with permission policies, plus per-window capture.
• Pick MCP tool groups right from the chat.
• Chat and PM map UI improvements and bug fixes.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Mới
- **Giao thức đồng bộ tin nhắn**: mỗi tin gửi có mã riêng; khi gửi lỗi hoặc mất kết nối, app thử lại cùng mã và máy chủ không tạo lượt trùng. Trạng thái tin (đang chờ, đã nhận, lỗi) hiện đúng khi mở lại conversation.
- **PM Mode**:
  - Khung chat bị khóa khi kế hoạch đang chạy hoặc đang kiểm chứng, kèm banner giải thích lý do và tiến độ.
  - Đổi điều phối viên (model PM) ngay khi kế hoạch đang chạy; điều phối viên mới nhận bàn giao đủ kế hoạch, task và sự kiện chưa xác nhận.
  - Bố cục sơ đồ kế hoạch PM mới.
- **Điều khiển máy tính qua MCP**: tác nhân điều khiển desktop Linux theo ngữ nghĩa, có phần cài đặt chính sách quyền trong app; bảng điều khiển desktop kết hợp màn hình và cửa sổ.
- **Chụp cửa sổ**: xem và điều khiển từng cửa sổ thay vì cả màn hình.
- **Nhóm công cụ MCP**: bật hoặc tắt từng nhóm công cụ cho conversation.

### Cải thiện
- Giao diện chat (ô nhập, thanh model, dock, thẻ lượt) và màn hình tổng quan được chỉnh lại.
- Tài liệu API trong app và `docs/API.md` được cập nhật theo các endpoint mới.

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: đổi điều phối viên sang provider khác (agy, Codex) và giao diện Flutter của phần đổi điều phối viên mới chỉ có unit test, chưa chạy với CLI thật.
