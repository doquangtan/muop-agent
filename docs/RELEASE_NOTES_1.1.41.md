# Ghi chú phát hành Mướp Agents 1.1.41 (build 41)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.41:
• Biểu tượng thương hiệu cho từng AI trong danh sách model.
• Kiểm tra sức khỏe điều phối PM và cải thiện thẻ sự kiện PM.
• Màn tổng quan quota và chi tiết quota được cập nhật.
</vi-VN>

<en-US>
Version 1.1.41:
• AI brand icons in the model lists.
• PM coordination health check and improved PM event rows.
• Updated quota overview and quota detail screens.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Mới
- **Biểu tượng thương hiệu AI** (`lib/core/theme/ai_brand.dart`, `lib/core/widgets/ai_brand_icon.dart`) dùng trong bộ chọn model và thẻ.
- **Kiểm tra sức khỏe điều phối PM** (`server/src/delegation/health.rs`).

### Cải thiện
- Điều phối PM: chuyển điều phối viên, bộ chọn model, thẻ sự kiện, thẻ kế hoạch và sơ đồ kế hoạch (`coordinator_switch_sheet.dart`, `delegation_model_picker.dart`, `pm_event_row.dart`, `pm_plan_banner_card.dart`, `pm_plan_map_screen.dart`).
- Tổng quan quota và chi tiết quota (`quota_overview_view.dart`, `quota_detail_sheet.dart`), màn tài khoản agy.
- Phân tích model subagent và chi tiết subagent (`subagent_model_parser.dart`, `subagent_detail_view.dart`).
- Cập nhật nhỏ ở đính kèm chat, kho dữ liệu, kết nối proxy và cài đặt máy chủ.

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: kiểm tra sức khỏe điều phối PM với sub-agent thật; biểu tượng AI trên mobile; màn quota với tài khoản thật; cài thật `.deb`/`.pkg` và cập nhật OTA.
