# Ghi chú phát hành Mướp Agents 1.1.37 (build 37)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.37:
• Chế độ PM trong chat và phần điều phối được đồng bộ tốt hơn.
• Chọn tài khoản CLI theo từng sandbox khi gửi tin trong chat.
• Lịch sử và trạng thái lượt chat đọc chính xác hơn.
</vi-VN>

<en-US>
Version 1.1.37:
• PM mode in chat and coordination stay in sync better.
• Choose the CLI sandbox account per chat message.
• Chat history and turn status are read more accurately.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Cải thiện
- Chế độ PM trong chat: tin nhắn gửi đi và tác động của lượt (`outgoing_message.dart`, `turn_pm_touch.dart`), chip chế độ PM (`pm_mode_chip.dart`), kế hoạch và lượt trong canvas (`pm_plans.dart`, `turns.dart`).
- Chọn tài khoản CLI sandbox cho lượt chat (`chat_repository_impl.dart`).
- Đọc lịch sử và trạng thái lượt: scanner (`list.rs`, `detail.rs`, `subagents.rs`, `transcript.rs`), đồng bộ conversation (`conversation_sync.rs`), bước Claude (`claude/code/steps.rs`).
- Ngữ cảnh điều phối PM (`delegation/context.rs`) và prompt bàn giao (`chat/handoff_prompt.rs`).

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: chế độ PM và điều phối với sub-agent thật; chọn tài khoản sandbox khi gửi tin; lịch sử lượt trên conversation lớn; cài thật `.deb`/`.pkg` và cập nhật OTA.
