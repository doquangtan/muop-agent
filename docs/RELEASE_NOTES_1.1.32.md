# Ghi chú phát hành Mướp Agents 1.1.32 (build 32)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.32:
• Sơ đồ PM hiển thị dạng văn phòng 2.5D: trạng thái công việc của từng agent.
• Explore: duyệt và sửa tệp trên máy chủ ngay trong app.
• Đánh thức máy chủ từ xa (Wake-on-LAN) và mở khóa màn hình.
• Hiển thị markdown trong chat được viết lại.
</vi-VN>

<en-US>
Version 1.1.32:
• PM plan map has a 2.5D office view showing each agent's work status.
• Explore: browse and edit server files directly in the app.
• Remote wake (Wake-on-LAN) and screen unlock.
• Rewritten markdown rendering in chat.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Mới
- **Văn phòng 2.5D của sơ đồ PM** (`lib/features/office_map/`, mục 8.34): cấp bậc theo công việc, hoạt cảnh nhận việc, giao việc và QC.
- **Explore workbench** (mục 8.33): duyệt, tạo, sửa và xóa tệp trên máy chủ; chia đôi với khung chat.
- **Đánh thức máy từ xa** (mục 8.35): Wake-on-LAN, khôi phục stream sau khi máy thức dậy, màn nhập PIN mở khóa (`server/src/wake/`, `api/wake.rs`).

### Cải thiện
- Hiển thị markdown trong chat được viết lại bằng `flutter_markdown_plus` (từ 1.1.31).
- Thao tác tệp phía máy chủ (`server/src/files/ops.rs`) và cập nhật luồng Claude (`claude_channel`, `claude_session`).

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: đánh thức máy bằng WoL trên phần cứng thật; văn phòng PM với sơ đồ lớn; explore và chỉnh sửa tệp trên máy chủ thật; cài thật `.deb`/`.pkg` và cập nhật OTA.
