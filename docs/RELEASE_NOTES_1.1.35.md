# Ghi chú phát hành Mướp Agents 1.1.35 (build 35)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.35:
• Thêm mục bật/tắt tính năng của máy chủ trong Cài đặt.
• Điều phối PM: đổi điều phối viên và khóa chat được xử lý ổn định hơn.
• Sơ đồ Văn phòng PM và màn mở khóa trên Linux được cải thiện.
</vi-VN>

<en-US>
Version 1.1.35:
• Added server feature toggles in Settings.
• PM coordination: switching the coordinator and chat locking are more reliable.
• Improved the PM office map and Linux screen unlock.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Mới
- **Bật/tắt tính năng của máy chủ** trong Cài đặt (`server/src/api/system_toggles.rs`, `lib/features/settings/presentation/server_system_toggles_section.dart`, repository và entities trong `lib/features/settings/`).

### Sửa
- Điều phối PM: đổi điều phối viên (`delegation/coordinator.rs`), khóa (`delegation/lock.rs`), bàn giao (`chat/handoff.rs`) và mô hình tài khoản của worker.
- Sơ đồ Văn phòng PM: nền bake, lớp nhân vật và vẽ sàn (`office_world_bake.dart`, `office_actor_layer.dart`, `office_floor_painter.dart`).
- Mở khóa màn hình và cài uinput trên Linux (`server/src/screen/unlock.rs`, `uinput_install.rs`), cổng màn hình (`portal.rs`).

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: bật/tắt tính năng máy chủ trên máy thật; đổi điều phối viên PM với sub-agent đang chạy; mở khóa Linux trên phần cứng thật; cài thật `.deb`/`.pkg` và cập nhật OTA.
