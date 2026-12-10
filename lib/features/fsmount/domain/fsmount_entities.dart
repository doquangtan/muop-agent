/// Một điểm mount trên máy này (phần tử của `GET /api/fsmount/list`). Dùng cho mount do lượt chat
/// và mount thủ công; máy phụ và máy chính dùng cùng cấu trúc.
class MountEntry {
  const MountEntry({
    required this.mountPoint,
    required this.originHost,
    required this.projectPath,
    required this.live,
    required this.connected,
    this.origin = '',
  });

  factory MountEntry.fromJson(Map<String, dynamic> json) => MountEntry(
    mountPoint: '${json['mountPoint'] ?? ''}',
    originHost: '${json['originHost'] ?? ''}',
    projectPath: '${json['projectPath'] ?? ''}',
    live: json['live'] == true,
    connected: json['connected'] == true,
    origin: '${json['origin'] ?? ''}',
  );

  /// Đường dẫn điểm mount trên máy này
  final String mountPoint;

  /// Tên máy gốc (máy có project)
  final String originHost;

  /// Đường dẫn project trên máy gốc
  final String projectPath;

  /// Điểm mount còn là FUSE đang gắn
  final bool live;

  /// Máy gốc đang trả lời
  final bool connected;

  /// Địa chỉ máy gốc đang dùng (có thể rỗng)
  final String origin;
}

/// Trạng thái hiển thị của một điểm mount
enum MountState {
  /// Không gắn (đã gỡ, hoặc chưa từng mount)
  unmounted,

  /// Đang gắn và máy gốc trả lời
  mounted,

  /// Đang gắn nhưng máy gốc mất kết nối (watchdog đang đếm thời gian)
  disconnected,
}

/// Hành động mà nút icon sẽ thực hiện khi được bấm
enum MountAction { mount, unmount }

/// Trạng thái của một điểm mount. Null (không có trong danh sách) nghĩa là chưa gắn.
MountState mountStateOf(MountEntry? entry) {
  if (entry == null || !entry.live) return MountState.unmounted;
  return entry.connected ? MountState.mounted : MountState.disconnected;
}

/// Bấm icon: chưa gắn thì mount; đang gắn (kể cả khi mất kết nối) thì gỡ.
MountAction mountActionFor(MountState state) =>
    state == MountState.unmounted ? MountAction.mount : MountAction.unmount;

/// Icon của project mount trên máy này (máy phụ): chỉ được gỡ khi đang gắn. Chưa gắn thì trả null
/// (khóa nút): chỉ máy chính mới mount project lên đây.
MountAction? localMountToggleAction(MountState state) =>
    state == MountState.unmounted ? null : MountAction.unmount;

/// Icon của project trên máy chính: mount / gỡ lên máy phụ qua cầu nối, chỉ khi máy phụ đang kết nối.
bool peerMountToggleEnabled({required bool peerConnected}) => peerConnected;

String _normalizePath(String path) => path.trim().replaceAll(RegExp(r'/+$'), '');

/// Điểm mount của project [projectPath] trên máy gốc (so khớp đường dẫn đã bỏ dấu `/` cuối)
MountEntry? findMountForProject(Iterable<MountEntry> mounts, String projectPath) {
  final want = _normalizePath(projectPath);
  if (want.isEmpty) return null;
  for (final mount in mounts) {
    if (_normalizePath(mount.projectPath) == want) return mount;
  }
  return null;
}

/// Điểm mount đặt tại [mountPoint] trên máy này (project mount là chính thư mục điểm mount)
MountEntry? findMountAt(Iterable<MountEntry> mounts, String mountPoint) {
  final want = _normalizePath(mountPoint);
  if (want.isEmpty) return null;
  for (final mount in mounts) {
    if (_normalizePath(mount.mountPoint) == want) return mount;
  }
  return null;
}

/// Kết quả đọc danh sách mount
class MountListResult {
  const MountListResult({
    required this.ok,
    this.mounts = const [],
    this.error = '',
  });

  factory MountListResult.failure(String error) =>
      MountListResult(ok: false, error: error);

  final bool ok;
  final List<MountEntry> mounts;
  final String error;
}

/// Kết quả mount / gỡ mount
class MountActionResult {
  const MountActionResult({required this.ok, this.error = ''});

  factory MountActionResult.failure(String error) =>
      MountActionResult(ok: false, error: error);

  final bool ok;
  final String error;
}
