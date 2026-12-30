# Ghi chú phát hành Mướp Agents 1.1.39 (build 39)

## Bản ngắn cho Google Play (tối đa 500 ký tự mỗi ngôn ngữ)

```
<vi-VN>
Bản 1.1.39:
• Nhận dạng giọng nói ngay trên thiết bị, có thể chọn chế độ máy chủ hoặc kết hợp.
• Cài đặt chọn cách nhận dạng giọng nói và tải mô hình.
• Cải thiện khung nhập giọng nói trong chat.
</vi-VN>

<en-US>
Version 1.1.39:
• On-device speech recognition, with a choice of server or hybrid mode.
• Settings let you pick how speech is recognized and manage the model.
• Improved voice input in chat.
</en-US>
```

## Bản đầy đủ (website, kênh phát hành khác)

### Mới
- **Nhận dạng giọng nói trên thiết bị (TinyASR)**: thư viện native `native/tinyasr_ffi` (Linux, Android, Apple) gọi qua FFI; kho mô hình và isolate trong `lib/features/asr/data/`.
- **Chọn chế độ nhận dạng** (`asr_execution_mode.dart`, `hybrid_asr_repository.dart`) và mục cài đặt trong `asr_settings_section.dart`.

### Cải thiện
- Khung nhập giọng nói trong chat (`voice_composer_widgets.dart`, `composer.dart`).
- Danh mục ASR và API trên máy chủ (`server/src/asr/catalog.rs`, `api/asr.rs`).
- Cập nhật phiên Claude, Codex và Agy cascade, đồng bộ conversation (`chat/claude_session.rs`, `codex_session.rs`, `agy_cascade.rs`).

### Gói phát hành
Linux `.deb` (máy chủ và ứng dụng), macOS `.pkg`, Android `.apk` và `.aab`, iOS `.ipa` (TrollStore).

> Chưa kiểm chứng: nhận dạng giọng nói trên thiết bị thật và mobile; chế độ kết hợp với mạng yếu; tải và quản lý mô hình; thu âm trên Linux và quyền micro trên Android và iOS; cài thật `.deb`/`.pkg` và cập nhật OTA.
