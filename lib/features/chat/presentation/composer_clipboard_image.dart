import 'dart:typed_data';

import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:pasteboard/pasteboard.dart';

/// Đọc ảnh đang có trong clipboard hệ thống (ảnh copy hoặc ảnh chụp màn hình).
/// Trả về `null` khi clipboard không có ảnh hoặc nền tảng không đọc được ảnh.
typedef ClipboardImageReader = Future<ChatImageAttachment?> Function();

/// Composer gọi hàm này khi người dùng dán (Ctrl+V / Cmd+V). Test thay bằng bản giả.
ClipboardImageReader clipboardImageReader = readSystemClipboardImage;

Future<ChatImageAttachment?> readSystemClipboardImage() async {
  final bytes = await _readImageBytes();
  if (bytes == null || bytes.isEmpty) return null;
  final stamp = DateTime.now().millisecondsSinceEpoch;
  return ChatImageAttachment(
    name: 'clipboard-$stamp.png',
    mimeType: 'image/png',
    bytes: bytes,
  );
}

Future<Uint8List?> _readImageBytes() async {
  try {
    // pasteboard trả về PNG (Linux qua GTK, macOS, Windows, Android, iOS)
    return await Pasteboard.image;
  } catch (_) {
    // Clipboard không có ảnh hoặc plugin lỗi: coi như không có ảnh để dán text
    return null;
  }
}
