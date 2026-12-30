import 'dart:typed_data';

import 'package:muop_agent/features/desktop/domain/desktop_entities.dart';

/// Thông tin một màn hình có sẵn trong phiên stream trên server
class ScreenDisplayInfo {
  const ScreenDisplayInfo({
    required this.index,
    required this.name,
    required this.width,
    required this.height,
    required this.active,
  });

  final int index;
  final String name;
  final int width;
  final int height;
  final bool active;

  factory ScreenDisplayInfo.fromJson(Map<String, dynamic> json) =>
      ScreenDisplayInfo(
        index: (json['index'] as num?)?.toInt() ?? 0,
        name: '${json['name'] ?? ''}',
        width: (json['width'] as num?)?.toInt() ?? 0,
        height: (json['height'] as num?)?.toInt() ?? 0,
        active: json['active'] == true,
      );
}

/// Một cửa sổ app có thể quay riêng (`GET /api/screen/windows`)
class ScreenWindowInfo {
  const ScreenWindowInfo({
    required this.id,
    required this.title,
    required this.app,
    this.width = 0,
    this.height = 0,
    this.focused = false,
    this.minimized = false,
  });

  final int id;
  final String title;

  /// Tên app (WM class trên Linux, tên ứng dụng trên macOS)
  final String app;
  final int width;
  final int height;
  final bool focused;
  final bool minimized;

  /// Tiêu đề hiển thị; cửa sổ không có tiêu đề thì dùng tên app
  String get label => title.trim().isNotEmpty ? title.trim() : app;

  factory ScreenWindowInfo.fromJson(Map<String, dynamic> json) =>
      ScreenWindowInfo(
        id: (json['id'] as num?)?.toInt() ?? 0,
        title: '${json['title'] ?? ''}',
        app: '${json['app'] ?? ''}',
        width: (json['w'] as num?)?.toInt() ?? 0,
        height: (json['h'] as num?)?.toInt() ?? 0,
        focused: json['focused'] == true,
        minimized: json['minimized'] == true,
      );
}

/// Kết quả hỏi danh sách cửa sổ: `needsExtension` khi máy chủ Linux chưa chạy tiện ích GNOME
class ScreenWindowList {
  const ScreenWindowList({
    required this.ok,
    this.windows = const [],
    this.error = '',
    this.needsExtension = false,
  });

  final bool ok;
  final List<ScreenWindowInfo> windows;
  final String error;
  final bool needsExtension;

  factory ScreenWindowList.fromJson(Map<String, dynamic> json) {
    final raw = json['windows'];
    return ScreenWindowList(
      ok: json['ok'] == true,
      error: '${json['error'] ?? ''}',
      needsExtension: json['needsExtension'] == true,
      windows: raw is List
          ? raw
                .whereType<Map<dynamic, dynamic>>()
                .map(
                  (m) =>
                      ScreenWindowInfo.fromJson(Map<String, dynamic>.from(m)),
                )
                .toList(growable: false)
          : const <ScreenWindowInfo>[],
    );
  }
}

/// Trạng thái quay màn hình trên server (`screen:status`)
class ScreenStatus {
  const ScreenStatus({
    this.streaming = false,
    this.starting = false,
    this.error = '',
    this.width = 1280,
    this.height = 720,
    this.viewerUrl = '',
    this.controlAvailable = false,
    this.controlError = '',
    this.activeScreen = 0,
    this.screens = const [],
    this.source = 'monitor',
    this.activeWindow,
    this.screenLocked = false,
  });

  /// Luồng đang chạy
  final bool streaming;

  /// Đang chờ người dùng xác nhận chia sẻ màn hình trên máy chủ
  final bool starting;

  /// Lỗi của lần bật gần nhất, rỗng nếu không có
  final String error;

  /// Chiều rộng khung hình (px)
  final int width;

  /// Chiều cao khung hình (px)
  final int height;

  /// Địa chỉ trang xem trên máy chủ (web app), rỗng khi chưa bật. Host được thay theo địa chỉ app đang kết nối.
  final String viewerUrl;

  /// Máy chủ sẵn sàng nhận sự kiện chuột và bàn phím từ xa
  final bool controlAvailable;

  /// Lý do máy chủ chưa điều khiển được (rỗng khi sẵn sàng)
  final String controlError;

  /// Chỉ số màn hình đang stream (`0`-based)
  final int activeScreen;

  /// Danh sách các màn hình trong phiên stream hiện tại
  final List<ScreenDisplayInfo> screens;

  /// Nguồn đang quay: `monitor` (cả màn hình) hoặc `window` (một cửa sổ)
  final String source;

  /// Cửa sổ đang quay (hoặc vừa quay xong) khi `source == 'window'`
  final ScreenWindowInfo? activeWindow;

  /// Máy chủ đang ở màn hình khóa (server phát realtime qua `screen:status`)
  final bool screenLocked;

  bool get isWindowSource => source == 'window';

  double get aspectRatio {
    if (width > 0 && height > 0) return width / height;
    return 16 / 9;
  }

  factory ScreenStatus.fromJson(Map<String, dynamic> json) {
    final height = (json['height'] as num?)?.toInt() ?? 720;
    final rawWidth = (json['width'] as num?)?.toInt() ?? 0;
    final width = rawWidth > 0 ? rawWidth : (height * 16 / 9).round();
    final rawScreens = json['screens'];
    final screens = rawScreens is List
        ? rawScreens
              .whereType<Map<dynamic, dynamic>>()
              .map(
                (m) => ScreenDisplayInfo.fromJson(Map<String, dynamic>.from(m)),
              )
              .toList(growable: false)
        : const <ScreenDisplayInfo>[];
    return ScreenStatus(
      streaming: json['streaming'] == true,
      starting: json['starting'] == true,
      error: '${json['error'] ?? ''}',
      width: width,
      height: height,
      viewerUrl: '${json['viewerUrl'] ?? ''}',
      controlAvailable: json['controlAvailable'] == true,
      controlError: '${json['controlError'] ?? ''}',
      activeScreen: (json['activeScreen'] as num?)?.toInt() ?? 0,
      screens: screens,
      source: json['source'] == 'window' ? 'window' : 'monitor',
      activeWindow: json['activeWindow'] is Map
          ? ScreenWindowInfo.fromJson(
              Map<String, dynamic>.from(json['activeWindow'] as Map),
            )
          : null,
      screenLocked: json['screenLocked'] == true,
    );
  }
}

/// Một khung hình JPEG của luồng màn hình. `seq` tăng dần theo server; gửi lại làm `after` khi xin khung kế tiếp.
class ScreenFrame {
  const ScreenFrame({required this.seq, required this.jpeg});

  final int seq;
  final Uint8List jpeg;
}

/// Một ô hình chữ nhật JPEG trong gói cập nhật 1080p (`GET /api/screen/tiles`).
class ScreenTile {
  const ScreenTile({
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    required this.jpeg,
  });

  final int x;
  final int y;
  final int width;
  final int height;
  final Uint8List jpeg;
}

/// Một gói cập nhật khung hình 1080p: toàn khung (`isFull == true`) hoặc chỉ các ô bẩn thay đổi.
class ScreenTileUpdate {
  const ScreenTileUpdate({
    required this.seq,
    required this.width,
    required this.height,
    required this.isFull,
    required this.tiles,
  });

  final int seq;
  final int width;
  final int height;
  final bool isFull;
  final List<ScreenTile> tiles;
}

/// Nút chuột gửi tới máy chủ (`screen:input`)
enum RemoteMouseButton {
  left('left'),
  right('right'),
  middle('middle');

  const RemoteMouseButton(this.wireName);
  final String wireName;
}

/// Sự kiện điều khiển chuột và bàn phím gửi từ client sang máy chủ qua `screen:input`.
class RemoteInputEvent {
  const RemoteInputEvent._(this._payload);

  final Map<String, dynamic> _payload;

  Map<String, dynamic> toJson() => Map<String, dynamic>.unmodifiable(_payload);

  /// Di chuyển con trỏ tới vị trí chuẩn hoá `(x, y)` trong `[0.0, 1.0]`
  factory RemoteInputEvent.move(double x, double y) => RemoteInputEvent._({
    'type': 'move',
    'x': x.clamp(0.0, 1.0),
    'y': y.clamp(0.0, 1.0),
  });

  /// Nhấn nút chuột (kèm toạ độ chuẩn hoá để đặt con trỏ chính xác trước khi nhấn)
  factory RemoteInputEvent.mouseDown(
    RemoteMouseButton button, {
    double? x,
    double? y,
  }) => RemoteInputEvent._({
    'type': 'mouse_down',
    'button': button.wireName,
    if (x != null) 'x': x.clamp(0.0, 1.0),
    if (y != null) 'y': y.clamp(0.0, 1.0),
  });

  /// Thả nút chuột
  factory RemoteInputEvent.mouseUp(
    RemoteMouseButton button, {
    double? x,
    double? y,
  }) => RemoteInputEvent._({
    'type': 'mouse_up',
    'button': button.wireName,
    if (x != null) 'x': x.clamp(0.0, 1.0),
    if (y != null) 'y': y.clamp(0.0, 1.0),
  });

  /// Cuộn chuột theo số nấc (dương = xuống / phải, âm = lên / trái)
  factory RemoteInputEvent.scroll(double dx, double dy) =>
      RemoteInputEvent._({'type': 'scroll', 'dx': dx, 'dy': dy});

  /// Nhấn phím theo mã chuẩn W3C (`KeyA`, `Enter`, `ControlLeft`, ...)
  factory RemoteInputEvent.keyDown(String key, {String? text}) =>
      RemoteInputEvent._({
        'type': 'key_down',
        'key': key,
        if (text != null && text.isNotEmpty) 'text': text,
      });

  /// Thả phím theo mã chuẩn W3C
  factory RemoteInputEvent.keyUp(String key) =>
      RemoteInputEvent._({'type': 'key_up', 'key': key});

  /// Gửi chuỗi văn bản UTF-8 (bàn phím điện thoại, gõ tiếng Việt, dán văn bản)
  factory RemoteInputEvent.text(String text) =>
      RemoteInputEvent._({'type': 'text', 'text': text});

  /// Nhả toàn bộ phím và nút chuột đang giữ
  factory RemoteInputEvent.releaseAll() =>
      const RemoteInputEvent._({'type': 'release_all'});
}

/// Kết quả xin cấp phép dùng chuột trên máy chủ (`POST /api/screen/authorize-pointer`).
class PointerAuthResult {
  const PointerAuthResult({
    required this.ok,
    this.policy = PointerPolicy.allow,
    this.error = '',
  });

  final bool ok;
  final PointerPolicy policy;
  final String error;

  factory PointerAuthResult.fromJson(Map<String, dynamic> json) =>
      PointerAuthResult(
        ok: json['ok'] == true,
        policy: PointerPolicy.fromApi(json['policy']?.toString()),
        error: '${json['error'] ?? ''}'.trim(),
      );

  factory PointerAuthResult.failure(
    String error, {
    PointerPolicy policy = PointerPolicy.deny,
  }) => PointerAuthResult(ok: false, policy: policy, error: error);
}

/// Sự kiện máy chủ chặn thao tác chuột từ xa do chính sách con trỏ (`screen:input-blocked`).
class PointerBlockedEvent {
  const PointerBlockedEvent({required this.policy, this.error = ''});

  final PointerPolicy policy;
  final String error;

  factory PointerBlockedEvent.fromJson(Map<String, dynamic> json) =>
      PointerBlockedEvent(
        policy: PointerPolicy.fromApi(json['policy']?.toString()),
        error: '${json['error'] ?? ''}'.trim(),
      );
}
