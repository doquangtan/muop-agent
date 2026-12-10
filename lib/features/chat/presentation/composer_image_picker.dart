import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';

/// Đuôi ảnh composer chấp nhận (khớp với server `server/src/chat/attachments.rs`).
const List<String> kComposerImageExtensions = ['png', 'jpg', 'jpeg', 'webp'];

/// Tham số gọi `FilePicker.pickFiles` để chọn ảnh đính kèm.
typedef ComposerImagePickRequest = ({
  FileType type,
  List<String>? allowedExtensions,
  DarwinOptions darwinOptions,
});

/// Chọn cách mở trình chọn ảnh theo nền tảng.
///
/// iOS: `FileType.custom` mở `UIDocumentPicker` (app Files), chỉ liệt kê file
/// nên không vào được Thư viện Ảnh. Vì vậy dùng `FileType.image` (PHPicker,
/// Thư viện Ảnh). `compatible` yêu cầu bản JPEG thay vì HEIC gốc, vì composer
/// chỉ nhận PNG/JPEG/WebP.
///
/// Nền tảng khác giữ hộp thoại file với bộ đuôi ảnh.
ComposerImagePickRequest composerImagePickRequest(TargetPlatform platform) {
  if (platform == TargetPlatform.iOS) {
    return (
      type: FileType.image,
      allowedExtensions: null,
      darwinOptions: const DarwinOptions(
        assetRepresentationMode: DarwinAssetRepresentationMode.compatible,
      ),
    );
  }
  return (
    type: FileType.custom,
    allowedExtensions: kComposerImageExtensions,
    darwinOptions: const DarwinOptions(),
  );
}
