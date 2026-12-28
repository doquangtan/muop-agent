enum OfficeZone {
  managerRoom,
  meetingRoom,
  codingFloor,
  qcRoom,
  docsRoom,
  lobby,
  lounge,
}

enum OfficeLoungeAction { coffee, movie, chat }

/// Hoạt động nghỉ ngơi kiểu NPC của trưởng phòng trong phòng làm việc riêng.
enum OfficeManagerIdleAction { coffee, window, board, sofa }

enum OfficeRank { manager, leader, staff, qc, assistant }

enum OfficeActivity {
  idle,
  waiting,
  receivingBrief,
  walkingToDesk,
  working,
  delivering,
  awaitingReview,
  inspecting,
  reporting,
  handingOver,
  done,
  blocked,
  failed,
}

enum OfficeTone { off, on, done, failed, blocked }

const kMaxDesks = 12;
const kLoungeCapacity = 8;

class OfficeActor {
  const OfficeActor({
    required this.id,
    required this.rank,
    required this.taskId,
    required this.title,
    required this.role,
    required this.model,
    required this.provider,
    required this.zone,
    this.deskSlot,
    required this.activity,
    required this.tone,
    this.visitActorId,
    this.assistantOf,
    this.action = '',
  });

  final String id;
  final OfficeRank rank;

  /// The plan task ID, stable across worker retries.
  final String taskId;
  final String title;
  final String role;
  final String model;
  final String provider;
  final OfficeZone zone;

  /// Zero-based slot in the actor's home zone, also reserved during visits.
  final int? deskSlot;
  final OfficeActivity activity;
  final OfficeTone tone;
  final String? visitActorId;
  final String? assistantOf;

  /// Hành động hiện tại của worker đang làm việc (một dòng ngắn từ luồng live,
  /// ví dụ `Đang suy luận…` hoặc dòng cuối của văn bản đang stream). Rỗng khi
  /// không có luồng live; giao diện chỉ hiển thị một dòng và cắt phần dư.
  final String action;

  @override
  bool operator ==(Object other) =>
      other is OfficeActor &&
      id == other.id &&
      rank == other.rank &&
      taskId == other.taskId &&
      title == other.title &&
      role == other.role &&
      model == other.model &&
      provider == other.provider &&
      zone == other.zone &&
      deskSlot == other.deskSlot &&
      activity == other.activity &&
      tone == other.tone &&
      visitActorId == other.visitActorId &&
      assistantOf == other.assistantOf &&
      action == other.action;

  @override
  int get hashCode => Object.hash(
    id,
    rank,
    taskId,
    title,
    role,
    model,
    provider,
    zone,
    deskSlot,
    activity,
    tone,
    visitActorId,
    assistantOf,
    action,
  );
}

class OfficeScene {
  const OfficeScene({
    required this.actors,
    required this.lobbyQueueCount,
    required this.doneCount,
    required this.overflowCount,
    required this.runningCount,
    required this.totalCount,
    required this.planStatus,
    required this.locked,
    required this.pendingDecision,
    this.loungeCount = 0,
  });

  final List<OfficeActor> actors;
  final int lobbyQueueCount;
  final int doneCount;
  final int overflowCount;
  final int runningCount;
  final int totalCount;
  final String planStatus;
  final bool locked;
  final bool pendingDecision;
  final int loungeCount;
}
