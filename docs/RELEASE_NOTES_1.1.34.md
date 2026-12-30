# Ghi chú phát hành Mướp Agents 1.1.34 (build 34)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.34:
• Sơ đồ Văn phòng PM chạy mượt hơn, có Chế độ nhẹ cho máy yếu.
• Đánh thức máy chủ và mở khóa màn hình trên Linux được cải thiện.
• Thêm nút khởi động lại máy chủ và sửa một số lỗi giao diện.
</vi-VN>

<en-US>
Version 1.1.34:
• PM office map runs more smoothly, with a Low power mode for weaker devices.
• Improved remote wake and screen unlock on Linux.
• Added a server restart button and fixed several interface issues.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Mới
- **Chế độ nhẹ cho Văn phòng PM** và điều tiết chất lượng theo khung hình (`lib/core/perf/`, `frame_governor`, mục 8.36).
- **Nền văn phòng nướng sẵn** (`office_world_bake.dart`): giảm việc vẽ lại nền khi cuộn và đổi trạng thái.
- **Đánh thức và mở khóa trên Linux**: extension GNOME (`packaging/gnome-wake/`), thẻ cài uinput (`linux_uinput_install_card.dart`), `server/src/screen/unlock.rs` và `uinput_install.rs`.

### Sửa
- Cập nhật chụp màn hình và portal (`server/src/screen/capture.rs`, `portal.rs`), socket và API liên quan.
- Nút khởi động lại máy chủ trong Cài đặt và nút đánh thức máy chủ.

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: hiệu năng Văn phòng trên máy yếu thật; đánh thức và mở khóa Linux trên phần cứng thật; thẻ cài uinput trên máy khác; cài thật `.deb`/`.pkg` và cập nhật OTA.
