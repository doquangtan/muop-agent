import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart'
    show shortPmModelName;
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/presentation/office_actor_sprite.dart';
import 'package:muop_agent/features/office_map/presentation/office_layout.dart';
import 'package:muop_agent/features/office_map/presentation/office_lounge_planner.dart';

/// Độ dài mỗi chu kỳ đổi hoạt động ngẫu nhiên trong phòng giải trí (giây).
const int kLoungeEpochSeconds = 24;

const int _kLoungeEpochMs = kLoungeEpochSeconds * 1000;

bool _isLoungeResident(OfficeActor actor) =>
    actor.rank != OfficeRank.assistant &&
    actor.rank != OfficeRank.manager &&
    actor.zone == OfficeZone.lounge &&
    actor.activity == OfficeActivity.done;

bool _hasManagerVisitors(OfficeScene scene) {
  final byId = <String, OfficeActor>{
    for (final actor in scene.actors) actor.id: actor,
  };
  for (final actor in scene.actors) {
    if (actor.rank == OfficeRank.assistant ||
        actor.rank == OfficeRank.manager) {
      continue;
    }
    if (actor.activity == OfficeActivity.reporting) return true;
    if (actor.activity == OfficeActivity.receivingBrief) {
      final visitId = actor.visitActorId;
      final leader = (visitId != null && visitId.isNotEmpty)
          ? byId[visitId]
          : null;
      final handedOverByLeader =
          leader != null &&
          leader.rank == OfficeRank.leader &&
          leader.activity == OfficeActivity.handingOver &&
          actor.deskSlot != null;
      if (!handedOverByLeader) return true;
    }
    if ((actor.activity == OfficeActivity.handingOver ||
            actor.activity == OfficeActivity.inspecting ||
            actor.activity == OfficeActivity.delivering) &&
        actor.visitActorId == 'manager') {
      return true;
    }
  }
  return false;
}

bool _isIdleManager(OfficeActor actor, {required bool hasManagerVisitors}) =>
    actor.rank == OfficeRank.manager &&
    actor.zone == OfficeZone.managerRoom &&
    actor.activity == OfficeActivity.idle &&
    !hasManagerVisitors;

/// Tính phân công hoạt động nghỉ ngơi kiểu NPC cho trưởng phòng tại [epoch],
/// hoặc `null` khi trưởng phòng đang làm việc / kiểm chứng / chờ / tiếp khách.
ManagerIdleAssignment? resolveOfficeManagerIdleAssignment(
  OfficeLayout layout,
  OfficeScene scene, {
  int epoch = 0,
}) {
  final hasVisitors = _hasManagerVisitors(scene);
  final hasIdleManager = scene.actors.any(
    (actor) => _isIdleManager(actor, hasManagerVisitors: hasVisitors),
  );
  if (!hasIdleManager) return null;
  return planManagerIdle(epoch: epoch, spots: layout.managerIdleSpots);
}

/// Tính phân công hoạt động giải trí cho các cư dân trong [scene] tại [epoch].
Map<String, LoungeAssignment> resolveOfficeLoungeAssignments(
  OfficeLayout layout,
  OfficeScene scene, {
  int epoch = 0,
}) {
  final residents =
      [
        for (final actor in scene.actors)
          if (_isLoungeResident(actor)) actor,
      ]..sort((a, b) {
        final slotA = a.deskSlot ?? 1 << 30;
        final slotB = b.deskSlot ?? 1 << 30;
        final bySlot = slotA.compareTo(slotB);
        if (bySlot != 0) return bySlot;
        return a.id.compareTo(b.id);
      });
  if (residents.isEmpty) return const <String, LoungeAssignment>{};
  return planLounge(
    residentIds: [for (final actor in residents) actor.id],
    epoch: epoch,
    spots: layout.loungeSpots,
  );
}

bool _pointsFaceLeft(OfficeLayout layout, Offset point, Offset lookAt) {
  final pointScreen = layout.projection.toScreen(point.dx, point.dy);
  final lookAtScreen = layout.projection.toScreen(lookAt.dx, lookAt.dy);
  return lookAtScreen.dx < pointScreen.dx;
}

bool _spotFacesLeft(OfficeLayout layout, OfficeLoungeSpot spot) =>
    _pointsFaceLeft(layout, spot.point, spot.lookAt);

/// Xác định khu vực bàn gốc của [actor] (kể cả khi đang đi sang phòng khác).
/// Kích thước bong bóng hành động trên đầu nhân vật (px, đã gồm padding).
const double _actionBubbleWidth = 150;
const double _actionBubbleHeight = 16;

/// Tên hiển thị trên thẻ tên nhân vật: tên model (bỏ tiền tố provider và mức
/// suy luận ở cuối như `-high`); chưa biết model thì dùng tên việc.
String officeActorTag(OfficeActor actor) {
  final model = shortPmModelName(actor.model.trim())
      .replaceFirst(
        RegExp(r'[-\s](low|medium|high|xhigh|max)$', caseSensitive: false),
        '',
      )
      .trim();
  return model.isNotEmpty ? model : actor.title.trim();
}

OfficeZone homeZoneOfActor(OfficeActor actor) {
  if (actor.rank == OfficeRank.manager) return OfficeZone.managerRoom;
  if (actor.rank == OfficeRank.qc) return OfficeZone.qcRoom;
  if (actor.role.trim().toLowerCase() == 'docs') return OfficeZone.docsRoom;
  return OfficeZone.codingFloor;
}

/// Trả về toạ độ lưới an toàn cho [zone] và [slot] (có thể `null` hoặc vượt
/// số ghế có sẵn trong [qcRoom]/[docsRoom]/[codingFloor]).
///
/// Không bao giờ ném [RangeError]; các slot vượt số ghế được rải đều quanh ghế
/// hiện có và luôn nằm gọn trong phần đi bộ của phòng.
Offset safeOfficeAnchor(
  OfficeLayout layout,
  OfficeZone zone, {
  int? slot,
  int crowdIndex = 0,
  int crowdCount = 1,
}) {
  final room = layout.zoneRect(zone);
  switch (zone) {
    case OfficeZone.codingFloor:
      return _indexedSeatAnchor(
        layout,
        zone,
        [for (final desk in layout.deskSlots) desk.gridPoint],
        slot,
        crowdIndex: crowdIndex,
        crowdCount: crowdCount,
      );
    case OfficeZone.qcRoom:
      return _indexedSeatAnchor(
        layout,
        zone,
        layout.qcSeats,
        slot,
        crowdIndex: crowdIndex,
        crowdCount: crowdCount,
      );
    case OfficeZone.docsRoom:
      return _indexedSeatAnchor(
        layout,
        zone,
        layout.docsSeats,
        slot,
        crowdIndex: crowdIndex,
        crowdCount: crowdCount,
      );
    case OfficeZone.lounge:
      final base = layout.anchorOf(zone, slot: slot);
      if (crowdCount <= 1) return _clampInsideRoom(base, room);
      return _spreadAround(
        base,
        room,
        index: crowdIndex,
        count: crowdCount,
        radiusX: 0.45,
        radiusY: 0.35,
      );
    case OfficeZone.managerRoom:
    case OfficeZone.meetingRoom:
    case OfficeZone.lobby:
      final base = layout.anchorOf(zone);
      if (crowdCount <= 1) return _clampInsideRoom(base, room);
      return _spreadAround(
        base,
        room,
        index: crowdIndex,
        count: crowdCount,
        radiusX: zone == OfficeZone.lobby ? 1.25 : 0.72,
        radiusY: zone == OfficeZone.lobby ? 0.75 : 0.45,
      );
  }
}

Offset _indexedSeatAnchor(
  OfficeLayout layout,
  OfficeZone zone,
  List<Offset> seats,
  int? slot, {
  int crowdIndex = 0,
  int crowdCount = 1,
}) {
  final room = layout.zoneRect(zone);
  if (seats.isEmpty) return room.center;

  final normalized = (slot ?? 0) < 0 ? 0 : (slot ?? 0);
  if (normalized < seats.length) {
    final base = layout.anchorOf(zone, slot: normalized);
    if (crowdCount <= 1) return _clampInsideRoom(base, room);
    return _spreadAround(
      base,
      room,
      index: crowdIndex,
      count: crowdCount,
      radiusX: 0.34,
      radiusY: 0.28,
    );
  }

  // Slot vượt số ghế của phòng: rải đều theo góc vàng quanh ghế tương ứng.
  final baseIndex = normalized % seats.length;
  final ring = normalized ~/ seats.length;
  final base = seats[baseIndex];
  const goldenAngle = 2.399963229728653;
  final angle = baseIndex * goldenAngle + ring * 1.05;
  final radius = 0.30 + (ring - 1) * 0.16;
  final candidate =
      base + Offset(math.cos(angle) * radius, math.sin(angle) * radius);
  return _clampInsideRoom(candidate, room);
}

Offset _spreadAround(
  Offset center,
  Rect room, {
  required int index,
  required int count,
  required double radiusX,
  required double radiusY,
}) {
  if (count <= 1) return _clampInsideRoom(center, room);
  final angle = (2 * math.pi * index) / count;
  final candidate =
      center + Offset(math.cos(angle) * radiusX, math.sin(angle) * radiusY);
  return _clampInsideRoom(candidate, room);
}

Offset _clampInsideRoom(Offset point, Rect room, {double margin = 0.24}) {
  final safeMarginX = math.min(margin, room.width * 0.25);
  final safeMarginY = math.min(margin, room.height * 0.25);
  return Offset(
    point.dx.clamp(room.left + safeMarginX, room.right - safeMarginX),
    point.dy.clamp(room.top + safeMarginY, room.bottom - safeMarginY),
  );
}

/// Tính vị trí đích trên lưới cho mọi nhân vật trong [scene].
///
/// Quy ước vị trí:
/// - Trưởng phòng ở [OfficeZone.managerRoom] (hoặc [meetingRoom]/[qcRoom] theo [actor.zone]).
/// - Nhân viên `receivingBrief` đứng trước bàn trưởng phòng ở `managerRoom`
///   (hoặc ngồi tại bàn của mình khi đang được `leader` đi tới bàn giao việc).
/// - `leader` khi `handingOver` đi tới cạnh bàn của cấp dưới ([visitActorId]).
/// - `qc` khi `inspecting` đi tới cạnh bàn của nhân viên ([visitActorId]);
///   khi `reporting` đi tới phòng trưởng phòng để báo lỗi.
/// - Nhân vật `blocked` ở sảnh chờ `lobby` (rải đều nếu nhiều người).
/// - Nhân vật `done` ở phòng giải trí `lounge` lấy vị trí từ [planLounge] theo
///   [epoch] (mặc định `0`).
/// - `assistant` đứng cạnh nhân vật chủ ([assistantOf]).
Map<String, Offset> resolveOfficeActorTargets(
  OfficeLayout layout,
  OfficeScene scene, {
  int epoch = 0,
}) {
  final byId = <String, OfficeActor>{
    for (final actor in scene.actors) actor.id: actor,
  };
  final loungeAssignments = resolveOfficeLoungeAssignments(
    layout,
    scene,
    epoch: epoch,
  );
  final managerIdle = resolveOfficeManagerIdleAssignment(
    layout,
    scene,
    epoch: epoch,
  );
  final targets = <String, Offset>{};
  final homeAnchors = <String, Offset>{};

  // Bước 1: tính vị trí bàn gốc cho từng nhân vật chính.
  for (final actor in scene.actors) {
    if (actor.rank == OfficeRank.assistant) continue;
    final home = homeZoneOfActor(actor);
    homeAnchors[actor.id] = safeOfficeAnchor(
      layout,
      home,
      slot: actor.deskSlot,
    );
  }

  // Gom nhóm các nhân vật cùng đứng trước bàn trưởng phòng hoặc tại sảnh chờ.
  final managerVisitors = <String>[];
  final lobbyStanders = <String>[];
  final hostVisitors = <String, List<String>>{};

  bool isHandedOverByLeader(OfficeActor actor) {
    final visitId = actor.visitActorId;
    if (visitId == null || visitId.isEmpty) return false;
    final leader = byId[visitId];
    return leader != null &&
        leader.rank == OfficeRank.leader &&
        leader.activity == OfficeActivity.handingOver &&
        actor.deskSlot != null;
  }

  for (final actor in scene.actors) {
    if (actor.rank == OfficeRank.assistant) continue;

    if (actor.rank == OfficeRank.manager) {
      if (managerIdle != null &&
          actor.zone == OfficeZone.managerRoom &&
          actor.activity == OfficeActivity.idle) {
        targets[actor.id] = managerIdle.spot.point;
      } else {
        targets[actor.id] = safeOfficeAnchor(layout, actor.zone);
      }
      continue;
    }

    if (actor.activity == OfficeActivity.reporting) {
      managerVisitors.add(actor.id);
      continue;
    }

    if (actor.activity == OfficeActivity.receivingBrief) {
      if (isHandedOverByLeader(actor)) {
        targets[actor.id] = homeAnchors[actor.id]!;
      } else {
        managerVisitors.add(actor.id);
      }
      continue;
    }

    if ((actor.activity == OfficeActivity.handingOver ||
            actor.activity == OfficeActivity.inspecting ||
            actor.activity == OfficeActivity.delivering) &&
        actor.visitActorId != null &&
        actor.visitActorId!.isNotEmpty) {
      final visitId = actor.visitActorId!;
      if (visitId == 'manager') {
        managerVisitors.add(actor.id);
      } else if (byId.containsKey(visitId)) {
        (hostVisitors[visitId] ??= []).add(actor.id);
      } else {
        targets[actor.id] = safeOfficeAnchor(
          layout,
          actor.zone,
          slot: actor.deskSlot,
        );
      }
      continue;
    }

    if (actor.zone == OfficeZone.lobby) {
      lobbyStanders.add(actor.id);
      continue;
    }

    if (_isLoungeResident(actor)) {
      final assigned = loungeAssignments[actor.id];
      if (assigned != null) {
        targets[actor.id] = assigned.spot.point;
        continue;
      }
    }

    targets[actor.id] = safeOfficeAnchor(
      layout,
      actor.zone,
      slot: actor.deskSlot,
    );
  }

  // Bước 2: xếp khách đứng trước bàn trưởng phòng trong managerRoom.
  final mgrRect = layout.zoneRect(OfficeZone.managerRoom);
  final visitorBase = Offset(
    layout.managerSeat.dx,
    layout.managerSeat.dy + 1.65,
  );
  for (var i = 0; i < managerVisitors.length; i++) {
    final id = managerVisitors[i];
    if (managerVisitors.length == 1) {
      targets[id] = _clampInsideRoom(visitorBase, mgrRect);
    } else {
      final spread = (i - (managerVisitors.length - 1) / 2) * 0.72;
      targets[id] = _clampInsideRoom(
        Offset(visitorBase.dx + spread, visitorBase.dy),
        mgrRect,
      );
    }
  }

  // Bước 3: xếp người chờ ở sảnh lobby.
  for (var i = 0; i < lobbyStanders.length; i++) {
    targets[lobbyStanders[i]] = safeOfficeAnchor(
      layout,
      OfficeZone.lobby,
      crowdIndex: i,
      crowdCount: lobbyStanders.length,
    );
  }

  // Bước 4: xếp khách đến bàn (leader handingOver, QC inspecting, delivering).
  // Đặt đứng ngay bên cạnh (ngang màn hình isometric) để cả hai nhân vật đều
  // nhìn rõ và bấm được riêng biệt, không bị che khuất.
  for (final entry in hostVisitors.entries) {
    final host = byId[entry.key]!;
    final hostZone = homeZoneOfActor(host);
    final hostRoom = layout.zoneRect(hostZone);
    final hostDesk = homeAnchors[host.id] ?? safeOfficeAnchor(layout, hostZone);
    final visitors = entry.value;
    // Khách đứng ở phía lối đi: bàn nằm nửa trái của phòng thì khách đứng bên
    // trái, nếu không đủ chỗ mới đổi bên. Tránh đứng đè lên bàn khác trong cụm.
    final roomRightSpace = hostRoom.right - hostDesk.dx;
    final roomLeftSpace = hostDesk.dx - hostRoom.left;
    final preferRight = hostDesk.dx >= hostRoom.center.dx
        ? roomRightSpace >= 0.95 || roomLeftSpace < 0.95
        : roomLeftSpace < 0.95 && roomRightSpace >= 0.95;
    for (var i = 0; i < visitors.length; i++) {
      final side = (i.isEven == preferRight) ? 1.0 : -1.0;
      final step = 1.0 + (i ~/ 2) * 0.55;
      final candidate =
          hostDesk + Offset(side * 0.78 * step, -side * 0.44 * step);
      targets[visitors[i]] = _clampInsideRoom(candidate, hostRoom);
    }
  }

  // Bước 5: xếp trợ lý đứng sát nhân vật chủ.
  final assistantsByParent = <String, List<OfficeActor>>{};
  for (final actor in scene.actors) {
    if (actor.rank != OfficeRank.assistant) continue;
    final parentId = actor.assistantOf ?? '';
    (assistantsByParent[parentId] ??= []).add(actor);
  }
  for (final entry in assistantsByParent.entries) {
    final parent = byId[entry.key];
    final parentPos =
        targets[entry.key] ?? safeOfficeAnchor(layout, OfficeZone.codingFloor);
    final parentZone = parent != null ? _zoneForPoint(layout, parentPos) : null;
    final parentRoom = parentZone != null
        ? layout.zoneRect(parentZone)
        : layout.zoneRect(OfficeZone.codingFloor);
    final list = entry.value;
    for (var i = 0; i < list.length; i++) {
      final step = 1.0 + i * 0.45;
      final candidate = parentPos + Offset(-0.72 * step, 0.40 * step);
      targets[list[i].id] = _clampInsideRoom(candidate, parentRoom);
    }
  }

  return targets;
}

OfficeZone? _zoneForPoint(OfficeLayout layout, Offset point) {
  for (final entry in layout.zones.entries) {
    final r = entry.value;
    if (point.dx >= r.left &&
        point.dx <= r.right &&
        point.dy >= r.top &&
        point.dy <= r.bottom) {
      return entry.key;
    }
  }
  return null;
}

/// Tìm đường an toàn qua [OfficeLayout.route], tự nắn điểm đầu nếu nhân vật
/// đang đứng ngay ranh giới hành lang lúc đổi cảnh đột ngột.
List<Offset> safeOfficeRoute(OfficeLayout layout, Offset from, Offset to) {
  if ((from - to).distance < 0.001) return [to];
  try {
    return layout.route(from, to);
  } on ArgumentError {
    final snappedFrom = _snapToWalkableInterior(layout, from);
    final snappedTo = _snapToWalkableInterior(layout, to);
    try {
      final route = layout.route(snappedFrom, snappedTo);
      if ((route.first - from).distance > 0.01) {
        return [from, ...route];
      }
      return route;
    } on ArgumentError {
      return [from, to];
    }
  }
}

Offset _snapToWalkableInterior(OfficeLayout layout, Offset point) {
  Rect? nearest;
  var bestDistance = double.infinity;
  for (final rect in [...layout.zones.values, ...layout.corridors]) {
    final clamped = Offset(
      point.dx.clamp(rect.left, rect.right),
      point.dy.clamp(rect.top, rect.bottom),
    );
    final d = (point - clamped).distance;
    if (d < bestDistance) {
      bestDistance = d;
      nearest = rect;
    }
  }
  if (nearest == null) return point;
  return _clampInsideRoom(point, nearest, margin: 0.12);
}

double _routeLength(List<Offset> route) {
  var total = 0.0;
  for (var i = 1; i < route.length; i++) {
    total += (route[i] - route[i - 1]).distance;
  }
  return total;
}

/// Lớp hiển thị và hoạt cảnh di chuyển các nhân vật trong văn phòng 2.5D.
///
/// - Di chuyển nhân vật dọc [OfficeLayout.route] khi [scene] thay đổi.
/// - Thời gian di chuyển tỉ lệ với độ dài đoạn đường.
/// - Sắp xếp độ sâu vẽ theo `gx + gy` để nhân vật phía trước che đúng phía sau.
/// - Chạy hoàn toàn bằng [ThrottledTicker], tôn trọng [reduceMotionOf].
/// - Không cập nhật trạng thái lạc quan: cảnh chỉ đổi theo [scene] từ máy chủ.
class OfficeActorLayer extends StatefulWidget {
  const OfficeActorLayer({
    super.key,
    required this.layout,
    required this.origin,
    required this.scene,
    this.previousScene,
    this.onTaskTap,
    this.clock,
    this.actorSize = 52.0,
    this.walkSpeedGridPerSecond = 4.6,
    this.fps = 24,
    this.walkFps,
    this.spriteFps = 12,
    this.decorativeAnimations = true,
    this.showActorTags = true,
  });

  final OfficeLayout layout;
  final Offset origin;
  final OfficeScene scene;
  final OfficeScene? previousScene;
  final void Function(String taskId)? onTaskTap;
  final DateTime Function()? clock;
  final double actorSize;
  final double walkSpeedGridPerSecond;
  final int fps;

  /// Tần số khung hình cho hoạt cảnh di chuyển. Nếu bỏ trống sẽ giữ giá trị [fps].
  final int? walkFps;

  /// Tần số khung hình cho đồng hồ hoạt ảnh lặp chung của mọi sprite trong lớp.
  final int spriteFps;

  /// Cho phép hoạt ảnh trang trí của sprite (hơi nước cà phê, dấu chấm chat...).
  /// Khi `false`, nhân vật vẫn đi bộ và làm việc bình thường.
  final bool decorativeAnimations;

  /// Hiển thị thẻ tên dưới chân nhân vật (vẫn giữ bong bóng hành động và nhãn trợ năng).
  final bool showActorTags;

  /// Tần số khung hình di chuyển thực tế (tối thiểu 1).
  int get effectiveWalkFps => math.max(1, walkFps ?? fps);

  /// Hook kiểm thử: đồng hồ mili-giây chung phát tới mọi [OfficeActorSprite] con.
  @visibleForTesting
  static ValueListenable<int> debugSharedClockMs(
    State<OfficeActorLayer> state,
  ) => (state as _OfficeActorLayerState)._sharedClockMs;

  /// Hook kiểm thử: trạng thái chạy của 3 [ThrottledTicker] trong lớp nhân vật.
  @visibleForTesting
  static ({bool walk, bool epoch, bool sprite}) debugTickerStates(
    State<OfficeActorLayer> state,
  ) {
    final s = state as _OfficeActorLayerState;
    return (
      walk: s._ticker.isRunning,
      epoch: s._epochTicker.isRunning,
      sprite: s._spriteTicker.isRunning,
    );
  }

  @override
  State<OfficeActorLayer> createState() => _OfficeActorLayerState();
}

class _OfficeActorLayerState extends State<OfficeActorLayer> {
  final ThrottledTicker _ticker = ThrottledTicker();
  final ThrottledTicker _epochTicker = ThrottledTicker();
  final ThrottledTicker _spriteTicker = ThrottledTicker();
  final ValueNotifier<int> _frameNotifier = ValueNotifier<int>(0);
  final ValueNotifier<int> _sharedClockMs = ValueNotifier<int>(0);
  final Map<String, _ActorMotionState> _motions = <String, _ActorMotionState>{};

  int _loungeEpoch = 0;
  int _sharedClockUs = 0;
  bool _initialized = false;
  bool _reduceMotion = false;
  bool _tickerOn = true;

  Duration get _tickInterval =>
      Duration(microseconds: (1000000 / widget.effectiveWalkFps).round());

  Duration get _spriteTickInterval =>
      Duration(microseconds: (1000000 / math.max(1, widget.spriteFps)).round());

  bool get _hasLoungeResidents => widget.scene.actors.any(_isLoungeResident);

  bool get _hasIdleManager {
    final hasVisitors = _hasManagerVisitors(widget.scene);
    return widget.scene.actors.any(
      (actor) => _isIdleManager(actor, hasManagerVisitors: hasVisitors),
    );
  }

  bool get _hasNpcWanderers => _hasLoungeResidents || _hasIdleManager;

  bool get _hasLoopingSprite {
    for (final motion in _motions.values) {
      final isMoving = motion.isMoving;
      final visualActor = _visualActorFor(motion.actor, isMoving: isMoving);
      final activeLounge = !isMoving ? motion.activeLoungeAssignment : null;
      final activeManagerIdle = !isMoving
          ? motion.activeManagerIdleAssignment
          : null;
      if (officeSpriteNeedsLoopAnimation(
        actor: visualActor,
        loungeAction: activeLounge?.action,
        managerIdleAction: activeManagerIdle?.action,
        decorativeAnimations: widget.decorativeAnimations,
      )) {
        return true;
      }
    }
    return false;
  }

  int _currentEpoch() {
    if (_reduceMotion) return 0;
    final now = (widget.clock ?? DateTime.now)();
    return now.millisecondsSinceEpoch ~/ _kLoungeEpochMs;
  }

  @override
  void initState() {
    super.initState();
    _ticker.period = const Duration(seconds: 60);
    _ticker.phase.addListener(_onTick);
    _epochTicker.period = const Duration(seconds: kLoungeEpochSeconds);
    _epochTicker.phase.addListener(_onEpochTick);
    _spriteTicker.period = const Duration(seconds: 60);
    _spriteTicker.phase.addListener(_onSpriteTick);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextReduce = reduceMotionOf(context);
    final nextTickerOn = tickerEnabledOf(context);
    final reduceChanged = nextReduce != _reduceMotion;
    _reduceMotion = nextReduce;
    _tickerOn = nextTickerOn;

    if (!_initialized) {
      _initialized = true;
      _applyScene(
        nextScene: widget.scene,
        previousScene: widget.previousScene,
        initialMount: true,
      );
    } else if (reduceChanged) {
      if (_reduceMotion) {
        _applyScene(
          nextScene: widget.scene,
          previousScene: null,
          initialMount: false,
        );
      } else {
        final nextEpoch = _currentEpoch();
        if (_hasNpcWanderers && nextEpoch != _loungeEpoch) {
          _applyLoungeEpochChange(nextEpoch);
        } else {
          _syncTickerState();
        }
      }
    } else {
      _syncTickerState();
    }
  }

  @override
  void didUpdateWidget(covariant OfficeActorLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    final actorsChanged = !listEquals(
      oldWidget.scene.actors,
      widget.scene.actors,
    );
    final layoutChanged = oldWidget.layout != widget.layout;
    final clockChanged = oldWidget.clock != widget.clock;
    final fpsChanged =
        oldWidget.fps != widget.fps ||
        oldWidget.walkFps != widget.walkFps ||
        oldWidget.spriteFps != widget.spriteFps ||
        oldWidget.decorativeAnimations != widget.decorativeAnimations;
    if (actorsChanged || layoutChanged) {
      _applyScene(
        nextScene: widget.scene,
        previousScene: widget.previousScene ?? oldWidget.scene,
        initialMount: false,
      );
    } else {
      if (clockChanged && !_reduceMotion && _hasNpcWanderers) {
        final nextEpoch = _currentEpoch();
        if (nextEpoch != _loungeEpoch) {
          _applyLoungeEpochChange(nextEpoch);
        }
      }
      if (fpsChanged) {
        _syncTickerState();
      }
    }
  }

  void _applyScene({
    required OfficeScene nextScene,
    required OfficeScene? previousScene,
    required bool initialMount,
  }) {
    final epoch = _currentEpoch();
    _loungeEpoch = epoch;
    final loungeAssignments = resolveOfficeLoungeAssignments(
      widget.layout,
      nextScene,
      epoch: epoch,
    );
    final managerIdle = resolveOfficeManagerIdleAssignment(
      widget.layout,
      nextScene,
      epoch: epoch,
    );
    final nextTargets = resolveOfficeActorTargets(
      widget.layout,
      nextScene,
      epoch: epoch,
    );
    final prevTargets = previousScene != null
        ? resolveOfficeActorTargets(widget.layout, previousScene, epoch: epoch)
        : const <String, Offset>{};

    final nextIds = <String>{};
    for (final actor in nextScene.actors) {
      nextIds.add(actor.id);
      final target = nextTargets[actor.id]!;
      final assignment = loungeAssignments[actor.id];
      final mgrAssignment = actor.rank == OfficeRank.manager
          ? managerIdle
          : null;
      final existing = _motions[actor.id];

      if (!_reduceMotion &&
          existing != null &&
          !existing.isDone &&
          (existing.route.last - target).distance < 0.02 &&
          existing.loungeAssignment == assignment &&
          existing.managerIdleAssignment == mgrAssignment) {
        _motions[actor.id] = _ActorMotionState(
          actor: actor,
          route: existing.route,
          durationUs: existing.durationUs,
          elapsedUs: existing.elapsedUs,
          delayUs: existing.delayUs,
          loungeAssignment: assignment,
          waitingLoungeAssignment: existing.waitingLoungeAssignment,
          managerIdleAssignment: mgrAssignment,
          waitingManagerIdleAssignment: existing.waitingManagerIdleAssignment,
        );
        continue;
      }

      Offset start;
      if (existing != null) {
        start = existing.currentGrid;
      } else if (prevTargets.containsKey(actor.id)) {
        start = prevTargets[actor.id]!;
      } else if (!initialMount &&
          !_reduceMotion &&
          actor.rank != OfficeRank.manager &&
          actor.rank != OfficeRank.assistant) {
        final targetZone = _zoneForPoint(widget.layout, target);
        start = targetZone != null
            ? widget.layout.doorPoint(targetZone)
            : target;
      } else {
        start = target;
      }

      if (_reduceMotion || (start - target).distance < 0.02) {
        _motions[actor.id] = _ActorMotionState.stationary(
          actor: actor,
          point: target,
          loungeAssignment: assignment,
          managerIdleAssignment: mgrAssignment,
        );
      } else {
        final route = safeOfficeRoute(widget.layout, start, target);
        final distance = _routeLength(route);
        final speed = math.max(0.5, widget.walkSpeedGridPerSecond);
        final durationMs = ((distance / speed) * 1000).clamp(320, 2800).round();
        _motions[actor.id] = _ActorMotionState(
          actor: actor,
          route: route,
          durationUs: durationMs * 1000,
          elapsedUs: 0,
          loungeAssignment: assignment,
          managerIdleAssignment: mgrAssignment,
        );
      }
    }

    _motions.removeWhere((id, _) => !nextIds.contains(id));
    _syncTickerState();
    _frameNotifier.value++;
  }

  void _applyLoungeEpochChange(int nextEpoch) {
    _loungeEpoch = nextEpoch;
    final assignments = resolveOfficeLoungeAssignments(
      widget.layout,
      widget.scene,
      epoch: nextEpoch,
    );
    final managerIdle = resolveOfficeManagerIdleAssignment(
      widget.layout,
      widget.scene,
      epoch: nextEpoch,
    );
    final hasVisitors = _hasManagerVisitors(widget.scene);
    var changed = false;
    for (final actor in widget.scene.actors) {
      if (_isIdleManager(actor, hasManagerVisitors: hasVisitors)) {
        final nextTarget =
            managerIdle?.spot.point ??
            safeOfficeAnchor(widget.layout, actor.zone);
        final existing = _motions[actor.id];
        final start = existing?.currentGrid ?? nextTarget;

        if (_reduceMotion || (start - nextTarget).distance < 0.02) {
          final prevAssignment = existing?.activeManagerIdleAssignment;
          _motions[actor.id] = _ActorMotionState.stationary(
            actor: actor,
            point: nextTarget,
            managerIdleAssignment: managerIdle,
          );
          if (prevAssignment != managerIdle) {
            changed = true;
          }
          continue;
        }

        final route = safeOfficeRoute(widget.layout, start, nextTarget);
        final distance = _routeLength(route);
        final speed = math.max(0.5, widget.walkSpeedGridPerSecond);
        final durationMs = ((distance / speed) * 1000).clamp(320, 2800).round();
        _motions[actor.id] = _ActorMotionState(
          actor: actor,
          route: route,
          durationUs: durationMs * 1000,
          elapsedUs: 0,
          managerIdleAssignment: managerIdle,
          waitingManagerIdleAssignment: existing?.activeManagerIdleAssignment,
        );
        changed = true;
        continue;
      }

      if (!_isLoungeResident(actor)) continue;
      final nextAssignment = assignments[actor.id];
      final nextTarget =
          nextAssignment?.spot.point ??
          safeOfficeAnchor(widget.layout, actor.zone, slot: actor.deskSlot);
      final existing = _motions[actor.id];
      final start = existing?.currentGrid ?? nextTarget;

      if (_reduceMotion || (start - nextTarget).distance < 0.02) {
        final prevAssignment = existing?.activeLoungeAssignment;
        _motions[actor.id] = _ActorMotionState.stationary(
          actor: actor,
          point: nextTarget,
          loungeAssignment: nextAssignment,
        );
        if (prevAssignment != nextAssignment) {
          changed = true;
        }
        continue;
      }

      final route = safeOfficeRoute(widget.layout, start, nextTarget);
      final distance = _routeLength(route);
      final speed = math.max(0.5, widget.walkSpeedGridPerSecond);
      final durationMs = ((distance / speed) * 1000).clamp(320, 2800).round();
      final shouldStagger = existing == null || !existing.isMoving;
      final delayMs = shouldStagger
          ? loungeStaggerDelayMs(actor.id, nextEpoch)
          : 0;
      _motions[actor.id] = _ActorMotionState(
        actor: actor,
        route: route,
        durationUs: durationMs * 1000,
        elapsedUs: 0,
        delayUs: delayMs * 1000,
        loungeAssignment: nextAssignment,
        waitingLoungeAssignment: existing?.activeLoungeAssignment,
      );
      if (delayMs == 0) {
        changed = true;
      }
    }

    _syncTickerState();
    if (changed) {
      _frameNotifier.value++;
    }
  }

  void _onEpochTick() {
    if (_reduceMotion ||
        !_tickerOn ||
        !_hasNpcWanderers ||
        !_epochTicker.isRunning) {
      _epochTicker.stop();
      return;
    }
    final nextEpoch = _currentEpoch();
    if (nextEpoch == _loungeEpoch) return;
    _applyLoungeEpochChange(nextEpoch);
  }

  bool get _hasActiveMotion => _motions.values.any((motion) => !motion.isDone);

  void _syncTickerState() {
    if (_reduceMotion || !_tickerOn || !_hasActiveMotion) {
      _ticker.stop();
    } else {
      _ticker.start(interval: _tickInterval);
    }

    if (_reduceMotion || !_tickerOn || !_hasNpcWanderers) {
      _epochTicker.stop();
    } else {
      _epochTicker.start(interval: const Duration(seconds: 1));
    }

    _syncSpriteTickerState();
  }

  void _syncSpriteTickerState() {
    if (_reduceMotion) {
      _spriteTicker.reset();
      _sharedClockUs = 0;
      _sharedClockMs.value = 0;
      return;
    }
    if (!_tickerOn || !_hasLoopingSprite) {
      _spriteTicker.stop();
      return;
    }
    _spriteTicker.start(interval: _spriteTickInterval);
  }

  void _onSpriteTick() {
    if (_reduceMotion || !_tickerOn || !_spriteTicker.isRunning) {
      return;
    }
    _sharedClockUs += _spriteTickInterval.inMicroseconds;
    _sharedClockMs.value = _sharedClockUs ~/ 1000;
  }

  void _onTick() {
    if (_reduceMotion) {
      _applyScene(
        nextScene: widget.scene,
        previousScene: null,
        initialMount: false,
      );
      return;
    }
    if (!_tickerOn || !_ticker.isRunning) {
      _ticker.stop();
      return;
    }
    final stepUs = _tickInterval.inMicroseconds;
    var anyRemaining = false;
    var needsRepaint = false;
    var motionStateChanged = false;
    for (final motion in _motions.values) {
      if (!motion.isDone) {
        final wasMoving = motion.isMoving;
        motion.elapsedUs = math.min(motion.totalUs, motion.elapsedUs + stepUs);
        if (wasMoving != motion.isMoving || motion.isDone) {
          motionStateChanged = true;
        }
        if (wasMoving || motion.isMoving || motion.isDone) {
          needsRepaint = true;
        }
        if (!motion.isDone) {
          anyRemaining = true;
        }
      }
    }
    if (!anyRemaining) {
      _ticker.stop();
    }
    if (motionStateChanged || !anyRemaining) {
      _syncSpriteTickerState();
    }
    if (needsRepaint) {
      _frameNotifier.value++;
    }
  }

  @override
  void dispose() {
    _ticker.phase.removeListener(_onTick);
    _ticker.dispose();
    _epochTicker.phase.removeListener(_onEpochTick);
    _epochTicker.dispose();
    _spriteTicker.phase.removeListener(_onSpriteTick);
    _spriteTicker.dispose();
    _frameNotifier.dispose();
    _sharedClockMs.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final highContrast = MediaQuery.highContrastOf(context);
    final size = widget.actorSize;

    return RepaintBoundary(
      child: ValueListenableBuilder<int>(
        valueListenable: _frameNotifier,
        builder: (context, _, _) {
          final positioned =
              _motions.values.map((motion) {
                final grid = motion.currentGrid;
                return (motion: motion, grid: grid, depth: grid.dx + grid.dy);
              }).toList()..sort((a, b) {
                final cmp = a.depth.compareTo(b.depth);
                if (cmp != 0) return cmp;
                return a.motion.actor.id.compareTo(b.motion.actor.id);
              });

          return Stack(
            clipBehavior: Clip.none,
            children: [
              for (final entry in positioned)
                _buildPositionedActor(
                  context: context,
                  motion: entry.motion,
                  grid: entry.grid,
                  size: size,
                  scheme: scheme,
                  highContrast: highContrast,
                ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildPositionedActor({
    required BuildContext context,
    required _ActorMotionState motion,
    required Offset grid,
    required double size,
    required ColorScheme scheme,
    required bool highContrast,
  }) {
    final actor = motion.actor;
    final screenPos =
        widget.origin + widget.layout.projection.toScreen(grid.dx, grid.dy);
    final isMoving = motion.isMoving;
    final visualActor = _visualActorFor(actor, isMoving: isMoving);
    final activeLounge = !isMoving ? motion.activeLoungeAssignment : null;
    final activeManagerIdle = !isMoving
        ? motion.activeManagerIdleAssignment
        : null;
    final loungeAction = activeLounge?.action;
    final managerIdleAction = activeManagerIdle?.action;
    final faceLeft = activeLounge != null
        ? _spotFacesLeft(widget.layout, activeLounge.spot)
        : activeManagerIdle != null
        ? _pointsFaceLeft(
            widget.layout,
            activeManagerIdle.spot.point,
            activeManagerIdle.spot.lookAt,
          )
        : false;
    final canTap = widget.onTaskTap != null && actor.taskId.isNotEmpty;
    final showAction =
        !isMoving &&
        (actor.activity == OfficeActivity.working ||
            (actor.rank == OfficeRank.manager &&
                actor.activity == OfficeActivity.inspecting)) &&
        actor.action.trim().isNotEmpty;
    final semantics = [
      officeRankLabel(actor.rank),
      if (actor.title.trim().isNotEmpty &&
          actor.title.trim() != officeRankLabel(actor.rank))
        actor.title.trim(),
      if (actor.model.trim().isNotEmpty) shortPmModelName(actor.model.trim()),
      if (actor.provider.trim().isNotEmpty) actor.provider.trim(),
      if (loungeAction != null)
        officeLoungeActionLabel(loungeAction)
      else if (managerIdleAction != null)
        officeManagerIdleActionLabel(managerIdleAction)
      else
        officeActivityLabel(actor.activity),
      if (showAction) actor.action.trim(),
    ].join(', ');

    final tagText = officeActorTag(actor);
    final showTag =
        widget.showActorTags &&
        actor.rank != OfficeRank.assistant &&
        tagText.isNotEmpty;
    const tagWidth = 112.0;
    final totalWidth = math.max(size, showTag ? tagWidth : size);
    final footY = size * 0.87;

    return Positioned(
      key: ValueKey('office-actor-${actor.id}'),
      left: screenPos.dx - totalWidth / 2,
      top: screenPos.dy - footY,
      width: totalWidth,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              OfficeActorSprite(
                actor: visualActor,
                size: size,
                semanticsLabel: semantics,
                loungeAction: loungeAction,
                managerIdleAction: managerIdleAction,
                faceLeft: faceLeft,
                ownRepaintBoundary: false,
                sharedClockMs: _sharedClockMs,
                decorativeAnimations: widget.decorativeAnimations,
                onTap: canTap ? () => widget.onTaskTap!(actor.taskId) : null,
              ),
              if (showTag)
                IgnorePointer(
                  key: ValueKey('office-actor-tag-${actor.id}'),
                  child: Container(
                    margin: const EdgeInsets.only(top: 1),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 1.5,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.surface.withValues(
                        alpha: highContrast ? 1.0 : 0.84,
                      ),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(
                        color: scheme.outlineVariant.withValues(
                          alpha: highContrast ? 0.95 : 0.60,
                        ),
                        width: 0.7,
                      ),
                    ),
                    child: Text(
                      tagText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: scheme.onSurface,
                        fontSize: 9.5,
                        fontWeight: FontWeight.w600,
                        height: 1.15,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          if (showAction)
            Positioned(
              left: (totalWidth - _actionBubbleWidth) / 2,
              width: _actionBubbleWidth,
              top: -(_actionBubbleHeight + 2),
              child: IgnorePointer(
                child: Center(
                  child: _buildActionBubble(
                    actor,
                    scheme: scheme,
                    highContrast: highContrast,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// Bong bóng hành động phía trên đầu: luôn đúng MỘT dòng, dài quá thì cắt
  /// bằng dấu chấm lửng (không xuống dòng, không đẩy rộng khung).
  Widget _buildActionBubble(
    OfficeActor actor, {
    required ColorScheme scheme,
    required bool highContrast,
  }) {
    return Container(
      key: ValueKey('office-actor-action-${actor.id}'),
      constraints: const BoxConstraints(maxWidth: _actionBubbleWidth),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(
          alpha: highContrast ? 1.0 : 0.92,
        ),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: scheme.primary.withValues(alpha: highContrast ? 0.95 : 0.55),
          width: 0.7,
        ),
      ),
      child: Text(
        actor.action.trim(),
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.center,
        style: TextStyle(
          color: scheme.onSurface,
          fontSize: 9,
          fontWeight: FontWeight.w500,
          height: 1.15,
        ),
      ),
    );
  }

  OfficeActor _visualActorFor(OfficeActor actor, {required bool isMoving}) {
    if (!isMoving) return actor;
    if (actor.activity == OfficeActivity.walkingToDesk ||
        actor.activity == OfficeActivity.delivering ||
        actor.activity == OfficeActivity.handingOver) {
      return actor;
    }
    return OfficeActor(
      id: actor.id,
      rank: actor.rank,
      taskId: actor.taskId,
      title: actor.title,
      role: actor.role,
      model: actor.model,
      provider: actor.provider,
      zone: actor.zone,
      deskSlot: actor.deskSlot,
      activity: OfficeActivity.walkingToDesk,
      tone: actor.tone,
      visitActorId: actor.visitActorId,
      assistantOf: actor.assistantOf,
      action: actor.action,
    );
  }
}

class _ActorMotionState {
  _ActorMotionState({
    required this.actor,
    required this.route,
    required this.durationUs,
    required this.elapsedUs,
    this.delayUs = 0,
    this.loungeAssignment,
    this.waitingLoungeAssignment,
    this.managerIdleAssignment,
    this.waitingManagerIdleAssignment,
  });

  factory _ActorMotionState.stationary({
    required OfficeActor actor,
    required Offset point,
    LoungeAssignment? loungeAssignment,
    ManagerIdleAssignment? managerIdleAssignment,
  }) => _ActorMotionState(
    actor: actor,
    route: [point],
    durationUs: 0,
    elapsedUs: 0,
    delayUs: 0,
    loungeAssignment: loungeAssignment,
    waitingLoungeAssignment: loungeAssignment,
    managerIdleAssignment: managerIdleAssignment,
    waitingManagerIdleAssignment: managerIdleAssignment,
  );

  final OfficeActor actor;
  final List<Offset> route;
  final int durationUs;
  final int delayUs;
  int elapsedUs;
  final LoungeAssignment? loungeAssignment;
  final LoungeAssignment? waitingLoungeAssignment;
  final ManagerIdleAssignment? managerIdleAssignment;
  final ManagerIdleAssignment? waitingManagerIdleAssignment;

  int get totalUs => delayUs + durationUs;

  bool get isDone => durationUs <= 0 || elapsedUs >= totalUs;

  bool get isWaitingToStart => !isDone && elapsedUs < delayUs;

  bool get isMoving => !isDone && !isWaitingToStart;

  LoungeAssignment? get activeLoungeAssignment {
    if (isDone) return loungeAssignment;
    if (isWaitingToStart) return waitingLoungeAssignment;
    return null;
  }

  ManagerIdleAssignment? get activeManagerIdleAssignment {
    if (isDone) return managerIdleAssignment;
    if (isWaitingToStart) return waitingManagerIdleAssignment;
    return null;
  }

  Offset get currentGrid {
    if (isDone) return route.last;
    if (isWaitingToStart) return route.first;
    final walkElapsedUs = elapsedUs - delayUs;
    final rawT = (walkElapsedUs / durationUs).clamp(0.0, 1.0);
    final easedT = Curves.easeInOutCubic.transform(rawT);
    return pointOnRoute(route, easedT);
  }
}
