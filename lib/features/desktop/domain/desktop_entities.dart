/// Chính sách dùng chuột trên máy chủ (`/api/desktop/policy`).
enum PointerPolicy {
  allow(
    apiValue: 'allow',
    label: 'Cho phép dùng chuột',
    shortDescription: 'Cho phép điều khiển chuột ngay mà không hỏi xác nhận.',
  ),
  deny(
    apiValue: 'deny',
    label: 'Không cho dùng chuột',
    shortDescription: 'Chặn mọi thao tác chuột, chỉ dùng điều khiển ngữ nghĩa (desk_*) và bàn phím.',
  );

  const PointerPolicy({
    required this.apiValue,
    required this.label,
    required this.shortDescription,
  });

  final String apiValue;
  final String label;
  final String shortDescription;

  static PointerPolicy fromApi(String? raw) {
    final normalized = raw?.trim().toLowerCase();
    return switch (normalized) {
      'deny' => PointerPolicy.deny,
      'allow' || 'confirm' => PointerPolicy.allow,
      _ => PointerPolicy.allow,
    };
  }
}

List<String> _stringList(Object? raw) {
  if (raw is! List) return const [];
  return raw.where((e) => e != null).map((e) => '$e').toList(growable: false);
}

String _errorText(Object? raw) => raw == null ? '' : '$raw'.trim();

/// Trạng thái điều khiển desktop không chiếm chuột (`GET /api/desktop/status`).
class DesktopStatus {
  const DesktopStatus({
    this.ok = false,
    this.supported = false,
    this.session = '',
    this.a11yEnabled = false,
    this.capabilities = const [],
    this.pointerEventsLast10Min = 0,
    this.pointerPolicy = PointerPolicy.allow,
    this.hints = const [],
    this.error = '',
  });

  final bool ok;
  final bool supported;
  final String session;
  final bool a11yEnabled;
  final List<String> capabilities;
  final int pointerEventsLast10Min;
  final PointerPolicy pointerPolicy;
  final List<String> hints;
  final String error;

  bool get hasAtspi => capabilities.contains('atspi');
  bool get isMacOS => session == 'macos';
  bool get hasMpris => capabilities.contains('mpris');

  factory DesktopStatus.fromJson(Map<String, dynamic> json) => DesktopStatus(
    ok: json['ok'] == true,
    supported: json['supported'] == true,
    session: '${json['session'] ?? ''}',
    a11yEnabled: json['a11yEnabled'] == true,
    capabilities: _stringList(json['capabilities']),
    pointerEventsLast10Min:
        (json['pointerEventsLast10Min'] as num?)?.toInt() ?? 0,
    pointerPolicy: PointerPolicy.fromApi(json['pointerPolicy']?.toString()),
    hints: _stringList(json['hints']),
    error: _errorText(json['error']),
  );

  factory DesktopStatus.failure(String error) =>
      DesktopStatus(ok: false, error: error);
}

/// Thông tin một cửa sổ của ứng dụng trên desktop.
class DesktopWindow {
  const DesktopWindow({
    required this.ref,
    required this.title,
    this.focused = false,
  });

  final String ref;
  final String title;
  final bool focused;

  /// Bí danh khớp tên biến tránh trùng `WidgetRef ref` trong widget Riverpod.
  String get nodeRef => ref;

  factory DesktopWindow.fromJson(Map<String, dynamic> json) => DesktopWindow(
    ref: '${json['ref'] ?? ''}',
    title: '${json['title'] ?? ''}',
    focused: json['focused'] == true,
  );
}

/// Thông tin một ứng dụng đang chạy được AT-SPI nhận diện (`GET /api/desktop/apps`).
class DesktopApp {
  const DesktopApp({
    required this.ref,
    required this.name,
    this.pid = 0,
    this.windows = const [],
  });

  final String ref;
  final String name;
  final int pid;
  final List<DesktopWindow> windows;

  /// Bí danh khớp tên biến tránh trùng `WidgetRef ref` trong widget Riverpod.
  String get nodeRef => ref;

  factory DesktopApp.fromJson(Map<String, dynamic> json) {
    final rawWindows = json['windows'];
    final windows = rawWindows is List
        ? rawWindows
              .whereType<Map<dynamic, dynamic>>()
              .map((w) => DesktopWindow.fromJson(Map<String, dynamic>.from(w)))
              .toList(growable: false)
        : const <DesktopWindow>[];
    return DesktopApp(
      ref: '${json['ref'] ?? ''}',
      name: '${json['name'] ?? ''}',
      pid: (json['pid'] as num?)?.toInt() ?? 0,
      windows: windows,
    );
  }
}

/// Kết quả liệt kê ứng dụng desktop (`GET /api/desktop/apps`).
class DesktopAppsResult {
  const DesktopAppsResult({
    required this.ok,
    this.apps = const [],
    this.error = '',
  });

  final bool ok;
  final List<DesktopApp> apps;
  final String error;

  factory DesktopAppsResult.fromJson(Map<String, dynamic> json) {
    final rawApps = json['apps'];
    final apps = rawApps is List
        ? rawApps
              .whereType<Map<dynamic, dynamic>>()
              .map((a) => DesktopApp.fromJson(Map<String, dynamic>.from(a)))
              .toList(growable: false)
        : const <DesktopApp>[];
    return DesktopAppsResult(
      ok: json['ok'] == true,
      apps: apps,
      error: _errorText(json['error']),
    );
  }

  factory DesktopAppsResult.failure(String error) =>
      DesktopAppsResult(ok: false, error: error);
}

/// Toạ độ khung chữ nhật của một phần tử giao diện trên desktop.
class DesktopBounds {
  const DesktopBounds({
    required this.x,
    required this.y,
    required this.w,
    required this.h,
    this.space = 'window',
  });

  final int x;
  final int y;
  final int w;
  final int h;
  final String space;

  factory DesktopBounds.fromJson(Map<String, dynamic> json) => DesktopBounds(
    x: (json['x'] as num?)?.toInt() ?? 0,
    y: (json['y'] as num?)?.toInt() ?? 0,
    w: (json['w'] as num?)?.toInt() ?? 0,
    h: (json['h'] as num?)?.toInt() ?? 0,
    space: '${json['space'] ?? ''}',
  );
}

/// Một phần tử trong cây trợ năng AT-SPI (`NodeInfo`).
class DesktopNode {
  const DesktopNode({
    required this.ref,
    required this.role,
    this.name = '',
    this.description = '',
    this.states = const [],
    this.actions = const [],
    this.text,
    this.value,
    this.bounds,
    this.depth = 0,
    this.parentRef,
    this.childCount = 0,
  });

  final String ref;
  final String role;
  final String name;
  final String description;
  final List<String> states;
  final List<String> actions;
  final String? text;
  final double? value;
  final DesktopBounds? bounds;
  final int depth;
  final String? parentRef;
  final int childCount;

  /// Bí danh khớp tên biến tránh trùng `WidgetRef ref` trong widget Riverpod.
  String get nodeRef => ref;
  bool get isEditable => states.contains('editable');
  bool get isFocused => states.contains('focused');

  factory DesktopNode.fromJson(Map<String, dynamic> json) {
    final rawBounds = json['bounds'];
    return DesktopNode(
      ref: '${json['ref'] ?? ''}',
      role: '${json['role'] ?? ''}',
      name: '${json['name'] ?? ''}',
      description: '${json['description'] ?? ''}',
      states: _stringList(json['states']),
      actions: _stringList(json['actions']),
      text: json['text']?.toString(),
      value: (json['value'] as num?)?.toDouble(),
      bounds: rawBounds is Map
          ? DesktopBounds.fromJson(Map<String, dynamic>.from(rawBounds))
          : null,
      depth: (json['depth'] as num?)?.toInt() ?? 0,
      parentRef: json['parentRef']?.toString(),
      childCount: (json['childCount'] as num?)?.toInt() ?? 0,
    );
  }
}

/// Kết quả đọc cây hoặc tìm phần tử AT-SPI (`POST /api/desktop/tree`, `/find`).
class DesktopTreeResult {
  const DesktopTreeResult({
    required this.ok,
    this.truncated = false,
    this.nodes = const [],
    this.error = '',
  });

  final bool ok;
  final bool truncated;
  final List<DesktopNode> nodes;
  final String error;

  factory DesktopTreeResult.fromJson(Map<String, dynamic> json) {
    final rawNodes = json['nodes'];
    final nodes = rawNodes is List
        ? rawNodes
              .whereType<Map<dynamic, dynamic>>()
              .map((n) => DesktopNode.fromJson(Map<String, dynamic>.from(n)))
              .toList(growable: false)
        : const <DesktopNode>[];
    return DesktopTreeResult(
      ok: json['ok'] == true,
      truncated: json['truncated'] == true,
      nodes: nodes,
      error: _errorText(json['error']),
    );
  }

  factory DesktopTreeResult.failure(String error) =>
      DesktopTreeResult(ok: false, error: error);
}

/// Kết quả thực thi hành động AT-SPI (`POST /api/desktop/act`).
class DesktopActResult {
  const DesktopActResult({
    required this.ok,
    this.performed = false,
    this.after,
    this.error = '',
  });

  final bool ok;
  final bool performed;
  final DesktopNode? after;
  final String error;

  factory DesktopActResult.fromJson(Map<String, dynamic> json) {
    final rawAfter = json['after'];
    return DesktopActResult(
      ok: json['ok'] == true,
      performed: json['performed'] == true,
      after: rawAfter is Map
          ? DesktopNode.fromJson(Map<String, dynamic>.from(rawAfter))
          : null,
      error: _errorText(json['error']),
    );
  }

  factory DesktopActResult.failure(String error) =>
      DesktopActResult(ok: false, error: error);
}

/// Kết quả đọc/ghi văn bản trên phần tử AT-SPI (`POST /api/desktop/text`).
class DesktopTextResult {
  const DesktopTextResult({
    required this.ok,
    this.performed = false,
    this.text,
    this.truncated = false,
    this.nextPosition,
    this.error = '',
  });

  final bool ok;
  final bool performed;
  final String? text;
  final bool truncated;
  final int? nextPosition;
  final String error;

  factory DesktopTextResult.fromJson(Map<String, dynamic> json) =>
      DesktopTextResult(
        ok: json['ok'] == true,
        performed: json['performed'] == true,
        text: json['text']?.toString(),
        truncated: json['truncated'] == true,
        nextPosition: (json['nextPosition'] as num?)?.toInt(),
        error: _errorText(json['error']),
      );

  factory DesktopTextResult.failure(String error) =>
      DesktopTextResult(ok: false, error: error);
}

/// Kết quả điều khiển trình phát đa phương tiện MPRIS (`POST /api/desktop/media`).
class DesktopMediaResult {
  const DesktopMediaResult({
    required this.ok,
    this.players = const [],
    this.player,
    this.status,
    this.title,
    this.positionUs,
    this.error = '',
  });

  final bool ok;
  final List<String> players;
  final String? player;
  final String? status;
  final String? title;
  final int? positionUs;
  final String error;

  factory DesktopMediaResult.fromJson(Map<String, dynamic> json) =>
      DesktopMediaResult(
        ok: json['ok'] == true,
        players: _stringList(json['players']),
        player: json['player']?.toString(),
        status: json['status']?.toString(),
        title: json['title']?.toString(),
        positionUs: (json['positionUs'] as num?)?.toInt(),
        error: _errorText(json['error']),
      );

  factory DesktopMediaResult.failure(String error) =>
      DesktopMediaResult(ok: false, error: error);
}

/// Sự kiện đồng bộ chính sách con trỏ theo thời gian thực (`desktop:policy`).
class DesktopPolicyEvent {
  const DesktopPolicyEvent({
    required this.policy,
    this.pointerEventsLast10Min = 0,
  });

  final PointerPolicy policy;
  final int pointerEventsLast10Min;

  factory DesktopPolicyEvent.fromJson(Map<String, dynamic> json) =>
      DesktopPolicyEvent(
        policy: PointerPolicy.fromApi(json['policy']?.toString()),
        pointerEventsLast10Min:
            (json['pointerEventsLast10Min'] as num?)?.toInt() ?? 0,
      );
}

/// Kết quả chung cho các thao tác desktop đơn giản (`enableA11y`, `launch`, `open`, `policy`).
class DesktopActionOutcome {
  const DesktopActionOutcome({
    required this.ok,
    this.error = '',
    this.a11yEnabled,
    this.pid,
    this.policy,
  });

  final bool ok;
  final String error;
  final bool? a11yEnabled;
  final int? pid;
  final PointerPolicy? policy;

  factory DesktopActionOutcome.fromJson(Map<String, dynamic> json) =>
      DesktopActionOutcome(
        ok: json['ok'] == true,
        error: _errorText(json['error']),
        a11yEnabled: json['a11yEnabled'] is bool
            ? json['a11yEnabled'] as bool
            : null,
        pid: (json['pid'] as num?)?.toInt(),
        policy: json['policy'] != null
            ? PointerPolicy.fromApi(json['policy']?.toString())
            : null,
      );

  factory DesktopActionOutcome.failure(String error) =>
      DesktopActionOutcome(ok: false, error: error);
}
