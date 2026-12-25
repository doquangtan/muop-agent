# Ghi chú phát hành Mướp Agents 1.1.22 (build 22)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.22:
• Cửa sổ ngữ cảnh: xem conversation đang dùng bao nhiêu token và chia theo từng phần (system prompt, công cụ, bộ nhớ, tin nhắn...).
• Kết quả công cụ có ảnh thì hiển thị ảnh ngay trong chat.
• Sửa lỗi nhỏ trong chat và màn hình tải xuống.
</vi-VN>

<en-US>
Version 1.1.22:
• Context window: see how many tokens a conversation uses and how they split (system prompt, tools, memory, messages...).
• Tool results that contain images now show the images in chat.
• Small chat and download screen fixes.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Mới
- **Cửa sổ ngữ cảnh (`/context`)**: mở bằng nút trên thanh tiêu đề (desktop, cột bên phải) hoặc mục "Cửa sổ ngữ cảnh" trong menu `⋯` (màn hẹp và điện thoại). Hiện tổng token đang dùng, giới hạn của model và từng nhóm token.
  - Claude: số đo thật từ Claude Code CLI, gồm system prompt, công cụ, MCP, skill, bộ nhớ và tin nhắn. Không gọi model nên không tốn token.
  - agy và Codex: tổng là số thật; phần chia nhỏ theo tin nhắn là ước tính và được ghi rõ trên màn hình.
- **Ảnh trong kết quả công cụ**: khi công cụ trả về ảnh (ví dụ đọc một tệp ảnh), ảnh hiện trong chi tiết của lượt.

### Cải thiện
- Thanh chọn model và khối tác vụ trong chat tiếp tục được chỉnh bố cục.

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: cửa sổ ngữ cảnh với agy và Codex thật (chỉ có số ước tính); cửa sổ ngữ cảnh của chuỗi bàn giao nhiều máy; ảnh trong kết quả công cụ trên Android và iOS; thời gian mở với conversation rất lớn.
