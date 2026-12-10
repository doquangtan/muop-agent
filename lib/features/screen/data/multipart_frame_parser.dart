import 'dart:convert';
import 'dart:typed_data';

import 'package:muop_agent/features/screen/domain/screen_entities.dart';

/// Ngưỡng bảo vệ bộ nhớ: bỏ đệm nếu dòng byte lỗi vượt 4 MB mà không tách được khung
const _maxBufferBytes = 4 * 1024 * 1024;

/// Tách từng khung JPEG từ luồng HTTP `multipart/x-mixed-replace` (`GET /api/screen/stream`).
/// Đọc `Content-Length` và `X-Frame-Seq` từ header mỗi phần nên không cần quét từng byte JPEG.
class MultipartFrameParser {
  Uint8List _buf = Uint8List(0);
  int _fallbackSeq = 0;

  /// Nạp một khối byte vừa nhận từ socket; trả về toàn bộ các khung JPEG đã đủ.
  List<ScreenFrame> push(List<int> chunk) {
    if (chunk.isEmpty) return const [];
    final merged = Uint8List(_buf.length + chunk.length);
    if (_buf.isNotEmpty) merged.setRange(0, _buf.length, _buf);
    merged.setRange(_buf.length, merged.length, chunk);
    _buf = merged;

    final frames = <ScreenFrame>[];
    var offset = 0;

    while (true) {
      // Tìm dấu phân cách header/body `\r\n\r\n`
      final headerEnd = _indexOfCrlfCrlf(_buf, offset);
      if (headerEnd == -1) break;

      final headerText = ascii.decode(
        _buf.sublist(offset, headerEnd),
        allowInvalid: true,
      );
      int? contentLength;
      int? seq;
      for (final rawLine in headerText.split('\r\n')) {
        final colon = rawLine.indexOf(':');
        if (colon <= 0) continue;
        final name = rawLine.substring(0, colon).trim().toLowerCase();
        final value = rawLine.substring(colon + 1).trim();
        if (name == 'content-length') {
          contentLength = int.tryParse(value);
        } else if (name == 'x-frame-seq') {
          seq = int.tryParse(value);
        }
      }

      final bodyStart = headerEnd + 4;
      if (contentLength == null || contentLength <= 0) {
        // Bỏ phần header không có Content-Length (ví dụ lời mở đầu trước boundary đầu tiên)
        offset = bodyStart;
        continue;
      }

      final bodyEnd = bodyStart + contentLength;
      if (bodyEnd > _buf.length) {
        // Chưa nhận đủ byte của khung hiện tại: đợi khối TCP kế tiếp
        break;
      }

      final jpeg = Uint8List.fromList(_buf.sublist(bodyStart, bodyEnd));
      _fallbackSeq = seq ?? (_fallbackSeq + 1);
      frames.add(ScreenFrame(seq: _fallbackSeq, jpeg: jpeg));

      offset = bodyEnd;
      // Bỏ `\r\n` kết thúc phần multipart (nếu có)
      if (offset + 2 <= _buf.length &&
          _buf[offset] == 0x0D &&
          _buf[offset + 1] == 0x0A) {
        offset += 2;
      }
    }

    if (offset > 0) {
      _buf = offset >= _buf.length
          ? Uint8List(0)
          : Uint8List.sublistView(_buf, offset);
    } else if (_buf.length > _maxBufferBytes) {
      _buf = Uint8List(0);
    }

    return frames;
  }

  static int _indexOfCrlfCrlf(Uint8List data, int start) {
    final limit = data.length - 3;
    for (var i = start; i < limit; i++) {
      if (data[i] == 0x0D &&
          data[i + 1] == 0x0A &&
          data[i + 2] == 0x0D &&
          data[i + 3] == 0x0A) {
        return i;
      }
    }
    return -1;
  }
}
