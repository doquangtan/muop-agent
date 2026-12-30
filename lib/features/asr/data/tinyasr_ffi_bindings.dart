import 'dart:convert';

export 'package:muop_agent/features/asr/data/tinyasr_ffi_bindings_stub.dart'
    if (dart.library.io) 'package:muop_agent/features/asr/data/tinyasr_ffi_bindings_io.dart'
    show isTinyAsrNativeAvailable;

/// Phiên bản thư viện TinyASR tối thiểu app chấp nhận (API một ngôn ngữ mỗi phiên).
const int kTinyAsrMinVersion = 10;

/// Kết quả ghép văn bản của một phiên TinyASR.
typedef TinyAsrTranscript = ({
  String committed,
  String partial,
  String combined,
});

/// Bộ ghép văn bản thuần Dart từ mảng event JSON của `tinyasr_session_push` /
/// `tinyasr_session_finish`. Khớp logic `server/src/asr/session.rs`:
/// `commit` nối thêm, `replace` thay toàn bộ phần đã chốt, `partial` thay bản nháp,
/// `eou` bỏ qua. Từ có `join == true` được nối liền, ngược lại cách một dấu cách.
class TinyAsrTranscriptAccumulator {
  String _committed = '';
  String _partial = '';

  String get committed => _committed;
  String get partial => _partial;
  String get combined => combine(_committed, _partial);

  TinyAsrTranscript get transcript =>
      (committed: _committed, partial: _partial, combined: combined);

  void reset() {
    _committed = '';
    _partial = '';
  }

  /// Áp một chuỗi JSON mảng event. Trả `true` nếu văn bản hiển thị thay đổi.
  /// JSON hỏng hoặc rỗng được bỏ qua (không ném ngoại lệ).
  bool applyJson(String? json) {
    if (json == null || json.trim().isEmpty) return false;
    final Object? decoded;
    try {
      decoded = jsonDecode(json);
    } on FormatException {
      return false;
    }
    if (decoded is! List) return false;
    final before = combined;
    for (final event in decoded) {
      if (event is Map) _applyEvent(event);
    }
    return combined != before;
  }

  void _applyEvent(Map<dynamic, dynamic> event) {
    switch (event['type']) {
      case 'commit':
        _committed = _appendWords(_committed, event['words']);
        _partial = '';
      case 'replace':
        _committed = _appendWords('', event['words']);
        _partial = '';
      case 'partial':
        final open = _appendWords('', event['open']);
        _partial = _appendWords(open, event['tail']);
      default:
        break; // `eou` và event lạ: không đổi văn bản.
    }
  }

  static String _appendWords(String target, Object? words) {
    if (words is! List) return target;
    final out = StringBuffer(target);
    var last = target.isEmpty ? '' : target[target.length - 1];
    for (final word in words) {
      if (word is! Map) continue;
      final text = word['text'];
      if (text is! String || text.isEmpty) continue;
      final join = word['join'] == true;
      if (!join && last.isNotEmpty && last != ' ' && last != '\n') {
        out.write(' ');
      }
      out.write(text);
      last = text[text.length - 1];
    }
    return out.toString();
  }

  /// Ghép phần đã chốt và phần đang mở thành một chuỗi liền mạch.
  static String combine(String committed, String partial) {
    final c = committed.trim();
    final p = partial.trim();
    if (c.isEmpty) return p;
    if (p.isEmpty) return c;
    return '$c $p';
  }
}
