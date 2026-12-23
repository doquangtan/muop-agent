import 'dart:typed_data';

import 'package:cross_file/cross_file.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:pasteboard/pasteboard.dart';

/// Đọc ảnh đang có trong clipboard hệ thống (ảnh copy hoặc ảnh chụp màn hình).
/// Trả về `null` khi clipboard không có ảnh hoặc nền tảng không đọc được ảnh.
typedef ClipboardImageReader = Future<ChatImageAttachment?> Function();

/// Đọc danh sách tệp đang có trong clipboard hệ thống (copy từ trình quản lý tệp).
/// Trả về danh sách rỗng khi clipboard không có tệp hoặc nền tảng không đọc được.
typedef ClipboardFilesReader = Future<List<XFile>> Function();

/// Composer gọi hàm này khi người dùng dán (Ctrl+V / Cmd+V). Test thay bằng bản giả.
ClipboardImageReader clipboardImageReader = readSystemClipboardImage;

/// Composer gọi hàm này sau [clipboardImageReader] khi dán. Test thay bằng bản giả.
ClipboardFilesReader clipboardFilesReader = readSystemClipboardFiles;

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

Future<List<XFile>> readSystemClipboardFiles() async {
  final rawPaths = await _readFilePaths();
  if (rawPaths.isEmpty) return const [];
  final files = <XFile>[];
  for (final raw in rawPaths) {
    final path = normalizeClipboardFilePath(raw);
    if (path.isEmpty) continue;
    files.add(XFile(path, name: clipboardFileBaseName(path)));
  }
  return files;
}

/// Chuẩn hóa đường dẫn tệp từ clipboard (hỗ trợ cả `file://` URI lẫn đường dẫn thuần).
String normalizeClipboardFilePath(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  if (trimmed.startsWith('file://')) {
    try {
      return Uri.parse(trimmed).toFilePath();
    } catch (_) {
      return '';
    }
  }
  return trimmed;
}

/// Lấy tên tệp từ đường dẫn mà không cần `dart:io`.
String clipboardFileBaseName(String path) {
  final normalized = path.replaceAll('\\', '/');
  final clean = normalized.endsWith('/') && normalized.length > 1
      ? normalized.substring(0, normalized.length - 1)
      : normalized;
  final slash = clean.lastIndexOf('/');
  return slash >= 0 ? clean.substring(slash + 1) : clean;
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

Future<List<String>> _readFilePaths() async {
  try {
    return await Pasteboard.files();
  } catch (_) {
    // Clipboard không có tệp hoặc plugin lỗi: coi như không có tệp để dán text
    return const [];
  }
}
