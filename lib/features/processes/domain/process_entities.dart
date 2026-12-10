/// Một tiến trình trên máy (task manager). `cpuPct` theo một nhân (có thể quá 100 khi đa luồng).
class ProcessRow {
  const ProcessRow({
    required this.pid,
    required this.ppid,
    required this.user,
    required this.state,
    required this.cpuPct,
    required this.rssKb,
    required this.memPct,
    required this.elapsedSecs,
    required this.command,
  });

  final int pid;
  final int ppid;
  final String user;
  final String state;
  final double cpuPct;
  final int rssKb;
  final double memPct;
  final int elapsedSecs;
  final String command;

  /// Tên hiển thị: tên tệp của lệnh (bỏ đường dẫn và tham số), ví dụ `/usr/bin/gnome-shell --mode=x` → `gnome-shell`
  String get name {
    final first = command.trim().split(RegExp(r'\s+')).first;
    if (first.isEmpty) return '[$pid]';
    final slash = first.lastIndexOf('/');
    final base = slash >= 0 ? first.substring(slash + 1) : first;
    return base.isEmpty ? command : base;
  }

  factory ProcessRow.fromJson(Map<String, dynamic> json) {
    return ProcessRow(
      pid: (json['pid'] as num?)?.toInt() ?? 0,
      ppid: (json['ppid'] as num?)?.toInt() ?? 0,
      user: '${json['user'] ?? ''}',
      state: '${json['state'] ?? ''}',
      cpuPct: (json['cpuPct'] as num?)?.toDouble() ?? 0,
      rssKb: (json['rssKb'] as num?)?.toInt() ?? 0,
      memPct: (json['memPct'] as num?)?.toDouble() ?? 0,
      elapsedSecs: (json['elapsedSecs'] as num?)?.toInt() ?? 0,
      command: '${json['command'] ?? ''}',
    );
  }
}

/// Mức sử dụng CPU của một nhân (giống htop)
class CpuCore {
  const CpuCore({required this.index, required this.usagePct});

  final int index;
  /// % của nhân đó trong khoảng đo gần nhất (0–100)
  final double usagePct;

  factory CpuCore.fromJson(Map<String, dynamic> json) {
    return CpuCore(
      index: (json['index'] as num?)?.toInt() ?? 0,
      usagePct: (json['usagePct'] as num?)?.toDouble() ?? 0,
    );
  }
}

/// Ảnh chụp tiến trình của một máy tại một thời điểm
class ProcessSnapshot {
  const ProcessSnapshot({
    required this.hostId,
    required this.hostName,
    required this.sampledAt,
    required this.cpuCount,
    required this.memTotalKb,
    required this.processes,
    this.cpuCores = const [],
    this.cpuTotalPct = -1,
  });

  final int hostId;
  final String hostName;
  final DateTime? sampledAt;
  final int cpuCount;
  final int memTotalKb;
  final List<ProcessRow> processes;
  /// % từng nhân; rỗng nếu máy không có số liệu theo nhân (macOS)
  final List<CpuCore> cpuCores;
  /// % CPU tổng của máy; -1 nếu không đo được
  final double cpuTotalPct;

  /// Tổng RAM của các tiến trình (KB), chỉ là ước lượng vì các tiến trình có thể dùng chung bộ nhớ
  int get processRssKb => processes.fold(0, (sum, p) => sum + p.rssKb);

  factory ProcessSnapshot.fromJson(Map<String, dynamic> json) {
    final rows = (json['processes'] as List?) ?? const [];
    return ProcessSnapshot(
      hostId: (json['hostId'] as num?)?.toInt() ?? 0,
      hostName: '${json['hostName'] ?? ''}',
      sampledAt: DateTime.tryParse('${json['sampledAt'] ?? ''}')?.toLocal(),
      cpuCount: (json['cpuCount'] as num?)?.toInt() ?? 0,
      memTotalKb: (json['memTotalKb'] as num?)?.toInt() ?? 0,
      cpuCores: ((json['cpuCores'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => CpuCore.fromJson(Map<String, dynamic>.from(e)))
          .toList(),
      cpuTotalPct: (json['cpuTotalPct'] as num?)?.toDouble() ?? -1,
      processes: rows
          .whereType<Map>()
          .map((e) => ProcessRow.fromJson(Map<String, dynamic>.from(e)))
          .toList(),
    );
  }
}

/// Kết quả đọc tiến trình (REST hoặc sự kiện socket)
class ProcessSnapshotResult {
  const ProcessSnapshotResult({
    required this.ok,
    required this.error,
    this.snapshot,
  });

  factory ProcessSnapshotResult.failure(String error) =>
      ProcessSnapshotResult(ok: false, error: error);

  final bool ok;
  final String error;
  final ProcessSnapshot? snapshot;

  factory ProcessSnapshotResult.fromJson(Map<String, dynamic> json) {
    final snap = json['snapshot'];
    return ProcessSnapshotResult(
      ok: json['ok'] == true,
      error: '${json['error'] ?? ''}',
      snapshot: snap is Map
          ? ProcessSnapshot.fromJson(Map<String, dynamic>.from(snap))
          : null,
    );
  }
}

/// Kết quả dừng tiến trình. `needsPassword` = cần mật khẩu sudo; `error` ghi lý do (ví dụ sai mật khẩu).
class ProcessKillResult {
  const ProcessKillResult({
    required this.ok,
    required this.error,
    this.needsPassword = false,
    this.passwordKind = '',
    this.snapshot,
  });

  factory ProcessKillResult.failure(String error) =>
      ProcessKillResult(ok: false, error: error);

  final bool ok;
  final String error;
  final bool needsPassword;
  final String passwordKind;
  final ProcessSnapshot? snapshot;

  factory ProcessKillResult.fromJson(Map<String, dynamic> json) {
    final snap = json['snapshot'];
    return ProcessKillResult(
      ok: json['ok'] == true,
      error: '${json['error'] ?? ''}',
      needsPassword: json['needsPassword'] == true,
      passwordKind: '${json['passwordKind'] ?? ''}',
      snapshot: snap is Map
          ? ProcessSnapshot.fromJson(Map<String, dynamic>.from(snap))
          : null,
    );
  }
}
