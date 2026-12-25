# Ghi chú phát hành Mướp Agents 1.1.27 (build 27)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.27:
• Cửa sổ ngữ cảnh chia chi tiết hơn cho agy và Codex.
• Cài đặt điều phối PM được chỉnh lại giao diện.
</vi-VN>

<en-US>
Version 1.1.27:
• The context window breaks down agy and Codex usage in more detail.
• PM coordinator settings have an updated interface.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Mới
- **Cửa sổ ngữ cảnh chi tiết cho agy và Codex**: phân rã token theo thành phần (`server/src/context_usage/agy.rs`, `codex.rs`) thay vì chỉ một tổng số.

### Cải thiện
- Giao diện cài đặt điều phối PM (`DelegationSettingsSection`) được cập nhật.

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: phân rã ngữ cảnh chi tiết với agy và Codex thật (chỉ kiểm chứng bằng unit test); giao diện cài đặt PM bằng thao tác thật.
