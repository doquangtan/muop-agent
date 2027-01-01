# Ghi chú phát hành Mướp Agents 1.1.42 (build 42)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.42:
• Thêm nhà cung cấp opencode để chat với agent qua opencode serve.
• Cải thiện điều phối PM: đánh thức, bộ chọn model và thẻ kế hoạch.
• Sửa và chỉnh giao diện chat: thao tác lượt, khung nhập, quota.
</vi-VN>

<en-US>
Version 1.1.42:
• Added the opencode provider to chat with agents through opencode serve.
• PM coordination improvements: wake, model picker and plan cards.
• Fixes and polish in chat: turn actions, composer and quota.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Mới
- **Nhà cung cấp opencode** (`opencode:<providerID>/<modelID>`, mục 8.38): chat qua `opencode serve` dùng chung.

### Cải thiện
- Điều phối PM: đánh thức, cài đặt, bộ chọn model, thẻ kế hoạch và sơ đồ kế hoạch (`delegation/`, `pm_plan_banner_card.dart`, `delegation_model_picker.dart`).
- Giao diện chat: thao tác lượt, khung nhập, chip chế độ quyền, câu hỏi, ngữ cảnh và quota (`turn_action_presenter.dart`, `dock.dart`, `model_bar.dart`).
- Bàn giao mô hình và tài liệu delta bàn giao (`handoff_model.dart`, mục 8.6v).

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: nhà cung cấp opencode với `opencode serve` thật; đánh thức và điều phối PM với sub-agent thật; cài thật `.deb`/`.pkg` và cập nhật OTA.
