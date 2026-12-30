import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'package:muop_agent/features/asr/data/tinyasr_ffi_bindings.dart'
    show kTinyAsrMinVersion;

typedef TinyAsrVersionC = Uint32 Function();
typedef TinyAsrVersionDart = int Function();
typedef TinyAsrLoadFileC =
    Pointer<Void> Function(
      Pointer<Utf8> asrPath,
      Pointer<Utf8> vadPath,
      Pointer<Uint8> err,
      IntPtr errLen,
    );
typedef TinyAsrLoadFileDart =
    Pointer<Void> Function(
      Pointer<Utf8> asrPath,
      Pointer<Utf8> vadPath,
      Pointer<Uint8> err,
      int errLen,
    );
typedef TinyAsrFreeC = Void Function(Pointer<Void> m);
typedef TinyAsrFreeDart = void Function(Pointer<Void> m);
typedef TinyAsrSetThreadsC = Void Function(Pointer<Void> m, Uint32 threads);
typedef TinyAsrSetThreadsDart = void Function(Pointer<Void> m, int threads);
typedef TinyAsrSessionNewC =
    Pointer<Void> Function(
      Pointer<Void> m,
      Pointer<Utf8> lang,
      Pointer<Void> clock,
      Uint32 beam,
      Int32 lowCpu,
      Pointer<Uint8> err,
      IntPtr errLen,
    );
typedef TinyAsrSessionNewDart =
    Pointer<Void> Function(
      Pointer<Void> m,
      Pointer<Utf8> lang,
      Pointer<Void> clock,
      int beam,
      int lowCpu,
      Pointer<Uint8> err,
      int errLen,
    );
typedef TinyAsrSessionPushC =
    Pointer<Utf8> Function(Pointer<Void> s, Pointer<Float> pcm, IntPtr n);
typedef TinyAsrSessionPushDart =
    Pointer<Utf8> Function(Pointer<Void> s, Pointer<Float> pcm, int n);
typedef TinyAsrSessionFinishC = Pointer<Utf8> Function(Pointer<Void> s);
typedef TinyAsrSessionFinishDart = Pointer<Utf8> Function(Pointer<Void> s);

/// Nạp `libtinyasr_ffi` theo nền tảng. Ném ngoại lệ nếu không tìm thấy thư viện.
DynamicLibrary openTinyAsrLibrary() {
  if (Platform.isIOS) return DynamicLibrary.process();
  if (Platform.isMacOS) {
    try {
      return DynamicLibrary.process();
    } catch (_) {
      return DynamicLibrary.open('libtinyasr_ffi.dylib');
    }
  }
  if (Platform.isAndroid) return DynamicLibrary.open('libtinyasr_ffi.so');
  if (Platform.isLinux) {
    final candidates = <String>[
      'libtinyasr_ffi.so',
      '${File(Platform.resolvedExecutable).parent.path}/lib/libtinyasr_ffi.so',
      '${Directory.current.path}/linux/libs/libtinyasr_ffi.so',
    ];
    Object? lastError;
    for (final path in candidates) {
      try {
        return DynamicLibrary.open(path);
      } catch (e) {
        lastError = e;
      }
    }
    throw UnsupportedError('Không nạp được libtinyasr_ffi.so: $lastError');
  }
  throw UnsupportedError(
    'TinyASR cục bộ chưa hỗ trợ ${Platform.operatingSystem}.',
  );
}

/// Các hàm C của TinyASR đã được ràng buộc. Dùng được trong bất kỳ Isolate nào.
class TinyAsrFfiBindings {
  TinyAsrFfiBindings._(DynamicLibrary lib)
    : version = lib.lookupFunction<TinyAsrVersionC, TinyAsrVersionDart>('tinyasr_version'),
      loadFile = lib.lookupFunction<TinyAsrLoadFileC, TinyAsrLoadFileDart>(
        'tinyasr_load_file',
      ),
      free = lib.lookupFunction<TinyAsrFreeC, TinyAsrFreeDart>('tinyasr_free'),
      setThreads = lib.lookupFunction<TinyAsrSetThreadsC, TinyAsrSetThreadsDart>(
        'tinyasr_set_threads',
      ),
      sessionNew = lib.lookupFunction<TinyAsrSessionNewC, TinyAsrSessionNewDart>(
        'tinyasr_session_new',
      ),
      sessionPush = lib.lookupFunction<TinyAsrSessionPushC, TinyAsrSessionPushDart>(
        'tinyasr_session_push',
      ),
      sessionFinish = lib.lookupFunction<TinyAsrSessionFinishC, TinyAsrSessionFinishDart>(
        'tinyasr_session_finish',
      ),
      sessionFree = lib.lookupFunction<TinyAsrFreeC, TinyAsrFreeDart>(
        'tinyasr_session_free',
      );

  /// Nạp thư viện và ràng buộc hàm. Ném ngoại lệ nếu thiếu thư viện/ký hiệu.
  factory TinyAsrFfiBindings.open() => TinyAsrFfiBindings._(openTinyAsrLibrary());

  final TinyAsrVersionDart version;
  final TinyAsrLoadFileDart loadFile;
  final TinyAsrFreeDart free;
  final TinyAsrSetThreadsDart setThreads;
  final TinyAsrSessionNewDart sessionNew;
  final TinyAsrSessionPushDart sessionPush;
  final TinyAsrSessionFinishDart sessionFinish;
  final TinyAsrFreeDart sessionFree;
}

bool? _cachedAvailable;

/// `true` nếu nạp được thư viện và `tinyasr_version() >= 10`. Không bao giờ ném.
bool isTinyAsrNativeAvailable() {
  final cached = _cachedAvailable;
  if (cached != null) return cached;
  try {
    final bindings = TinyAsrFfiBindings.open();
    return _cachedAvailable = bindings.version() >= kTinyAsrMinVersion;
  } catch (_) {
    return _cachedAvailable = false;
  }
}

/// Đọc chuỗi lỗi C (NUL-terminated) trong bộ đệm [err] dài [len].
String readTinyAsrError(Pointer<Uint8> err, int len, String fallback) {
  final bytes = err.asTypedList(len);
  final end = bytes.indexOf(0);
  final size = end < 0 ? len : end;
  if (size == 0) return fallback;
  return String.fromCharCodes(bytes.sublist(0, size));
}
