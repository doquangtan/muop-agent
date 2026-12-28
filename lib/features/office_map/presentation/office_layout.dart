import 'dart:math' as math;
import 'dart:ui' show Offset, Rect;

import '../domain/office_models.dart';
import 'furniture/office_furniture_kind.dart';
import 'office_floor_plan.dart';

class OfficeProjection {
  const OfficeProjection({this.tileWidth = 64})
    : assert(tileWidth > 0 && tileWidth < double.infinity);

  final double tileWidth;
  double get tileHeight => tileWidth / 2;

  Offset toScreen(double gx, double gy, [double gz = 0]) => Offset(
    (gx - gy) * (tileWidth / 2),
    (gx + gy - 2 * gz) * (tileHeight / 2),
  );

  /// Maps a projected point on the floor (z = 0) back to the grid.
  Offset toGrid(Offset screen) {
    final difference = screen.dx / tileWidth;
    final sum = screen.dy / tileHeight;
    return Offset(sum + difference, sum - difference);
  }
}

/// The direction the person seated at the desk faces in grid space.
enum DeskFacing { negativeY, positiveY }

class DeskSlot {
  const DeskSlot({
    required this.index,
    required this.gridPoint,
    required this.facing,
  });

  final int index;
  final Offset gridPoint;
  final DeskFacing facing;
}

/// Một điểm hoạt động cố định trong phòng giải trí.
class OfficeLoungeSpot {
  const OfficeLoungeSpot({
    required this.id,
    required this.action,
    required this.point,
    required this.lookAt,
    this.group = -1,
  });

  final int id;
  final OfficeLoungeAction action;
  final Offset point;
  final Offset lookAt;
  final int group;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is OfficeLoungeSpot &&
          other.id == id &&
          other.action == action &&
          other.point == point &&
          other.lookAt == lookAt &&
          other.group == group;

  @override
  int get hashCode => Object.hash(id, action, point, lookAt, group);
}

/// Một điểm nghỉ ngơi cố định của trưởng phòng trong phòng làm việc riêng.
class OfficeManagerIdleSpot {
  const OfficeManagerIdleSpot({
    required this.id,
    required this.action,
    required this.point,
    required this.lookAt,
  });

  final int id;
  final OfficeManagerIdleAction action;
  final Offset point;
  final Offset lookAt;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is OfficeManagerIdleSpot &&
          other.id == id &&
          other.action == action &&
          other.point == point &&
          other.lookAt == lookAt;

  @override
  int get hashCode => Object.hash(id, action, point, lookAt);
}

class OfficeLayout {
  OfficeLayout({this.projection = const OfficeProjection()})
    : screenBounds = _projectedBounds(projection);

  static const wallHeight = 0.75;
  static const _pinHeight = 1.25;
  static const _epsilon = 1e-9;

  static const _plan = kOfficeFloorPlan;

  static final List<_Area> _areas = List<_Area>.unmodifiable([
    for (final room in _plan.rooms) _Area(room),
    for (final hall in _plan.corridors) _Area(hall),
  ]);
  static final Map<String, int> _areaIndex = {
    for (final (index, area) in _areas.indexed) area.def.id: index,
  };
  static final List<_Door> _doors = List<_Door>.unmodifiable([
    for (final (index, def) in _plan.doors.indexed)
      _Door(index, def, _areaIndex[def.roomA]!, _areaIndex[def.roomB]!),
  ]);

  static final Map<OfficeZone, OfficeRoomDef> _roomByZone =
      Map<OfficeZone, OfficeRoomDef>.unmodifiable({
        for (final room in _plan.rooms)
          if (room.zone != null) room.zone!: room,
      });
  static final Map<OfficeZone, Rect> _zones =
      Map<OfficeZone, Rect>.unmodifiable({
        for (final entry in _roomByZone.entries) entry.key: entry.value.rect,
      });
  static final List<Rect> _corridors = List<Rect>.unmodifiable([
    for (final hall in _plan.corridors) hall.rect,
  ]);

  static List<OfficeFurniture> _furnitureIn(
    OfficeZone zone,
    OfficeFurnitureKind kind,
  ) {
    final rect = _roomByZone[zone]!.rect;
    return [
      for (final item in kOfficeFurniture)
        if (item.kind == kind && rect.contains(Offset(item.gx, item.gy))) item,
    ];
  }

  static final List<DeskSlot> _desks = List<DeskSlot>.unmodifiable([
    for (final (index, desk) in _furnitureIn(
      OfficeZone.codingFloor,
      OfficeFurnitureKind.workDesk,
    ).indexed)
      DeskSlot(
        index: index,
        gridPoint: desk.seatPoint!,
        facing: desk.quarterTurns == 2
            ? DeskFacing.positiveY
            : DeskFacing.negativeY,
      ),
  ]);
  static final Offset _managerSeat = _furnitureIn(
    OfficeZone.managerRoom,
    OfficeFurnitureKind.managerDesk,
  ).single.seatPoint!;
  static final List<Offset> _qcSeats = List<Offset>.unmodifiable([
    for (final bench in _furnitureIn(
      OfficeZone.qcRoom,
      OfficeFurnitureKind.labBench,
    ))
      bench.seatPoint!,
  ]);
  static final List<Offset> _docsSeats = List<Offset>.unmodifiable([
    for (final chair in _furnitureIn(
      OfficeZone.docsRoom,
      OfficeFurnitureKind.officeChair,
    ))
      chair.seatPoint!,
  ]);
  static final List<OfficeLoungeSpot> _loungeSpots =
      List<OfficeLoungeSpot>.unmodifiable(_buildLoungeSpots());
  static final List<OfficeManagerIdleSpot> _managerIdleSpots =
      List<OfficeManagerIdleSpot>.unmodifiable(_buildManagerIdleSpots());
  static final List<OfficeWallSegment> _walls =
      List<OfficeWallSegment>.unmodifiable(_buildWalls());

  final OfficeProjection projection;

  /// The projected extent of the floors, low walls and room pin anchors.
  final Rect screenBounds;

  Map<OfficeZone, Rect> get zones => _zones;
  List<Rect> get corridors => _corridors;
  List<DeskSlot> get deskSlots => _desks;
  Offset get managerSeat => _managerSeat;
  List<Offset> get qcSeats => _qcSeats;
  List<Offset> get docsSeats => _docsSeats;
  List<OfficeLoungeSpot> get loungeSpots => _loungeSpots;
  List<OfficeManagerIdleSpot> get managerIdleSpots => _managerIdleSpots;
  Offset get lobbyStandingPoint => _standingPoint(OfficeZone.lobby);

  /// Phòng (không gồm hành lang) theo thứ tự khai báo.
  List<OfficeRoomDef> get rooms => _plan.rooms;

  /// Hành lang.
  List<OfficeRoomDef> get halls => _plan.corridors;
  List<OfficeDoorDef> get doors => _plan.doors;
  List<OfficeWindowDef> get windows => _plan.windows;
  List<OfficeFurniture> get furniture => kOfficeFurniture;

  /// Tường đã gộp cạnh chung, chừa khoảng hở cửa; tường ngoài kèm cửa sổ.
  List<OfficeWallSegment> get walls => _walls;

  Rect zoneRect(OfficeZone zone) => zones[zone]!;

  /// Phòng hoặc hành lang chứa điểm [grid] (nửa mở: trái/trên thuộc, phải/dưới
  /// thuộc ô kế tiếp), ném [ArgumentError] nếu ngoài sàn.
  OfficeRoomDef roomOf(Offset grid) {
    for (final area in _areas) {
      final rect = area.rect;
      if (grid.dx >= rect.left &&
          grid.dx < rect.right &&
          grid.dy >= rect.top &&
          grid.dy < rect.bottom) {
        return area.def;
      }
    }
    for (final area in _areas) {
      if (area.rect.contains(grid)) return area.def;
    }
    throw ArgumentError.value(grid, 'grid point', 'Outside the floor plan');
  }

  /// The center of the doorway, on the grid boundary shared with the hall.
  /// Là cửa đầu tiên khai báo của phòng, ưu tiên cửa ra hành lang.
  Offset doorPoint(OfficeZone zone) {
    final index = _areaIndex[_roomByZone[zone]!.id]!;
    _Door? fallback;
    for (final door in _doors) {
      if (door.a != index && door.b != index) continue;
      final other = door.a == index ? door.b : door.a;
      if (_areas[other].def.isHall) return door.def.point;
      fallback ??= door;
    }
    return fallback!.def.point;
  }

  /// A screen-space attachment point for the room label.
  Offset pinAnchor(OfficeZone zone) => _projectPin(projection, zoneRect(zone));

  /// A floor position. In zones with indexed seats, the default is slot zero.
  Offset anchorOf(OfficeZone zone, {int? slot}) => switch (zone) {
    OfficeZone.managerRoom => managerSeat,
    OfficeZone.meetingRoom => _standingPoint(zone),
    OfficeZone.codingFloor => deskSlots[slot ?? 0].gridPoint,
    OfficeZone.qcRoom => qcSeats[slot ?? 0],
    OfficeZone.docsRoom => docsSeats[slot ?? 0],
    OfficeZone.lobby => lobbyStandingPoint,
    OfficeZone.lounge => _loungeSpots[(slot ?? 0) % _loungeSpots.length].point,
  };

  static List<OfficeLoungeSpot> _buildLoungeSpots() {
    final tv = _furnitureIn(
      OfficeZone.lounge,
      OfficeFurnitureKind.wallTv,
    ).single;
    final tvTarget = Offset(tv.gx, tv.gy);
    final machine = _furnitureIn(
      OfficeZone.lounge,
      OfficeFurnitureKind.coffeeMachine,
    ).single;
    final machineTarget = Offset(machine.gx, machine.gy);
    final sofas = _furnitureIn(OfficeZone.lounge, OfficeFurnitureKind.sofa);
    final armchairs = _furnitureIn(
      OfficeZone.lounge,
      OfficeFurnitureKind.armchair,
    );
    final tables = _furnitureIn(
      OfficeZone.lounge,
      OfficeFurnitureKind.roundTable,
    );

    final spots = <OfficeLoungeSpot>[];
    void addSpot(
      OfficeLoungeAction action,
      Offset point,
      Offset lookAt, {
      int group = -1,
    }) {
      spots.add(
        OfficeLoungeSpot(
          id: spots.length,
          action: action,
          point: point,
          lookAt: lookAt,
          group: group,
        ),
      );
    }

    // Khu cà phê: đứng trước máy pha và quầy, nhìn về phía máy pha.
    for (final point in [
      Offset(machine.gx + 0.85, machine.gy - 0.30),
      Offset(machine.gx + 0.90, machine.gy + 0.35),
      Offset(machine.gx + 0.90, machine.gy + 1.05),
      Offset(machine.gx + 0.90, machine.gy + 1.75),
    ]) {
      addSpot(OfficeLoungeAction.coffee, point, machineTarget);
    }

    // Khu xem phim: 3 chỗ mỗi sofa + 1 chỗ mỗi armchair, nhìn về TV treo tường.
    for (final sofa in sofas) {
      for (final dx in const [-0.70, 0.0, 0.70]) {
        addSpot(
          OfficeLoungeAction.movie,
          Offset(sofa.gx + dx, sofa.gy - 0.05),
          tvTarget,
        );
      }
    }
    for (final chair in armchairs) {
      addSpot(OfficeLoungeAction.movie, Offset(chair.gx, chair.gy), tvTarget);
    }

    // Khu trò chuyện: 2 nhóm quanh 2 bàn tròn, mỗi nhóm 2 điểm đối diện cách 1.1 ô.
    for (final (groupIndex, table) in tables.indexed) {
      final halfSpan = table.rotatedSize.width / 2 + 0.10;
      final left = Offset(table.gx - halfSpan, table.gy);
      final right = Offset(table.gx + halfSpan, table.gy);
      addSpot(OfficeLoungeAction.chat, left, right, group: groupIndex);
      addSpot(OfficeLoungeAction.chat, right, left, group: groupIndex);
    }

    // Điểm đứng/trò chuyện dự phòng ở khoảng sàn trống.
    addSpot(
      OfficeLoungeAction.chat,
      const Offset(5.95, 12.15),
      const Offset(4.20, 12.15),
    );
    addSpot(
      OfficeLoungeAction.chat,
      const Offset(1.85, 13.30),
      const Offset(3.10, 14.05),
    );

    return spots;
  }

  static List<OfficeManagerIdleSpot> _buildManagerIdleSpots() {
    final room = _roomByZone[OfficeZone.managerRoom]!.rect;
    final coffeeTable = _furnitureIn(
      OfficeZone.managerRoom,
      OfficeFurnitureKind.coffeeTable,
    ).single;
    final board = _furnitureIn(
      OfficeZone.managerRoom,
      OfficeFurnitureKind.whiteboard,
    ).single;
    final sofa = _furnitureIn(
      OfficeZone.managerRoom,
      OfficeFurnitureKind.sofa,
    ).single;

    final coffeeTableCenter = Offset(coffeeTable.gx, coffeeTable.gy);
    return [
      // Uống cà phê bên bàn trà trong góc tiếp khách của phòng trưởng phòng.
      OfficeManagerIdleSpot(
        id: 0,
        action: OfficeManagerIdleAction.coffee,
        point: Offset(coffeeTable.gx, coffeeTable.gy - 0.95),
        lookAt: coffeeTableCenter,
      ),
      // Đứng ngắm cảnh qua vách kính hướng đông.
      OfficeManagerIdleSpot(
        id: 1,
        action: OfficeManagerIdleAction.window,
        point: Offset(room.right - 0.65, 3.85),
        lookAt: Offset(room.right, 3.85),
      ),
      // Đứng xem bảng biểu (whiteboard) trên tường bắc, lệch trái ghế ngồi.
      OfficeManagerIdleSpot(
        id: 2,
        action: OfficeManagerIdleAction.board,
        point: Offset(board.gx - 0.90, board.gy + 0.72),
        lookAt: Offset(board.gx, board.gy),
      ),
      // Ngồi sofa nghỉ ngơi, hướng về phía bàn trà và trung tâm phòng.
      OfficeManagerIdleSpot(
        id: 3,
        action: OfficeManagerIdleAction.sofa,
        point: Offset(sofa.gx, sofa.gy - 0.05),
        lookAt: coffeeTableCenter,
      ),
    ];
  }

  static Offset _standingPoint(OfficeZone zone) {
    final room = _roomByZone[zone]!;
    return room.stand ?? room.rect.center;
  }

  /// Routes floor points through doorways and along the halls' center lines.
  /// Endpoints may lie inside a room, in a hall or at a doorway.
  ///
  /// Đường đi là đường ngắn nhất trên đồ thị khu vực (phòng và hành lang nối
  /// qua cửa), xác định và đối xứng: `route(b, a)` là đảo ngược của
  /// `route(a, b)`.
  List<Offset> route(Offset fromGrid, Offset toGrid) {
    if (fromGrid == toGrid) return [fromGrid];
    if (_isBefore(toGrid, fromGrid)) {
      return route(toGrid, fromGrid).reversed.toList();
    }

    final fromArea = _areaAt(fromGrid);
    final toArea = _areaAt(toGrid);
    if (fromArea == toArea) {
      return _walk(_areas[fromArea], fromGrid, toGrid);
    }

    // Dijkstra trên các cửa: dist[d] là chi phí đứng tại điểm cửa d.
    final count = _doors.length;
    final dist = List<double>.filled(count, double.infinity);
    final previous = List<int>.filled(count, -1);
    final via = List<int>.filled(count, fromArea);
    final settled = List<bool>.filled(count, false);
    for (final door in _doors) {
      if (door.a != fromArea && door.b != fromArea) continue;
      dist[door.index] = _walkLength(
        _walk(_areas[fromArea], fromGrid, door.def.point),
      );
    }
    while (true) {
      var current = -1;
      for (var index = 0; index < count; index++) {
        if (settled[index] || dist[index] == double.infinity) continue;
        if (current < 0 || dist[index] < dist[current]) current = index;
      }
      if (current < 0) break;
      settled[current] = true;
      final door = _doors[current];
      for (final areaIndex in [door.a, door.b]) {
        for (final next in _doors) {
          if (settled[next.index]) continue;
          if (next.a != areaIndex && next.b != areaIndex) continue;
          final cost =
              dist[current] +
              _walkLength(
                _walk(_areas[areaIndex], door.def.point, next.def.point),
              );
          if (cost < dist[next.index]) {
            dist[next.index] = cost;
            previous[next.index] = current;
            via[next.index] = areaIndex;
          }
        }
      }
    }

    var best = -1;
    var bestCost = double.infinity;
    for (final door in _doors) {
      if (door.a != toArea && door.b != toArea) continue;
      if (dist[door.index] == double.infinity) continue;
      final cost =
          dist[door.index] +
          _walkLength(_walk(_areas[toArea], door.def.point, toGrid));
      if (cost < bestCost) {
        best = door.index;
        bestCost = cost;
      }
    }
    if (best < 0) {
      throw StateError('No walkable route from $fromGrid to $toGrid');
    }

    final chain = <int>[];
    for (var door = best; door >= 0; door = previous[door]) {
      chain.add(door);
    }
    final doorsInOrder = chain.reversed.toList();
    final points = [fromGrid];
    void extend(List<Offset> walk) {
      for (final point in walk.skip(1)) {
        if (point != points.last) points.add(point);
      }
    }

    extend(
      _walk(_areas[fromArea], fromGrid, _doors[doorsInOrder.first].def.point),
    );
    for (var index = 1; index < doorsInOrder.length; index++) {
      final door = _doors[doorsInOrder[index]];
      final before = _doors[doorsInOrder[index - 1]];
      extend(_walk(_areas[via[door.index]], before.def.point, door.def.point));
    }
    extend(_walk(_areas[toArea], _doors[best].def.point, toGrid));
    return points;
  }

  static bool _isBefore(Offset a, Offset b) =>
      a.dx < b.dx || (a.dx == b.dx && a.dy < b.dy);

  static double _walkLength(List<Offset> points) {
    var total = 0.0;
    for (var index = 1; index < points.length; index++) {
      total += (points[index] - points[index - 1]).distance;
    }
    return total;
  }

  /// Chỉ số khu vực chứa [point]; điểm trên cửa thuộc hành lang của cửa.
  static int _areaAt(Offset point) {
    for (final (index, area) in _areas.indexed) {
      if (area.containsInterior(point)) return index;
    }
    for (final door in _doors) {
      if ((door.def.point - point).distanceSquared > _epsilon) continue;
      final aIsHall = _areas[door.a].def.isHall;
      final bIsHall = _areas[door.b].def.isHall;
      if (bIsHall && !aIsHall) return door.b;
      return door.a;
    }
    for (final (index, area) in _areas.indexed) {
      if (area.def.isHall && area.rect.contains(point)) return index;
    }
    for (final (index, area) in _areas.indexed) {
      if (area.rect.contains(point)) return index;
    }
    throw ArgumentError.value(
      point,
      'grid point',
      'Outside the walkable floor',
    );
  }

  /// Đoạn đi trong một khu vực: thẳng trong phòng, qua đường tim trong hành lang.
  static List<Offset> _walk(_Area area, Offset start, Offset end) {
    final points = [start];
    if (start == end) return points;

    final rect = area.rect;
    if (area.def.isHall) {
      final horizontal = rect.width >= rect.height;
      final startOnLine = horizontal
          ? Offset(start.dx, rect.center.dy)
          : Offset(rect.center.dx, start.dy);
      final endOnLine = horizontal
          ? Offset(end.dx, rect.center.dy)
          : Offset(rect.center.dx, end.dy);
      // A center-line waypoint keeps the walk off the wall when two doors
      // open along the same edge of a hall.
      if (startOnLine != endOnLine) {
        if (startOnLine != start) points.add(startOnLine);
        if (endOnLine != end) points.add(endOnLine);
      }
    }
    points.add(end);
    return points;
  }

  static List<OfficeWallSegment> _buildWalls() {
    // Gom các cạnh theo (hướng, đường), tách tại mọi đầu mút, bỏ khoảng hở cửa.
    final lines = <(bool, double), List<(double, double, int)>>{};
    for (final (index, area) in _areas.indexed) {
      final rect = area.rect;
      for (final y in [rect.top, rect.bottom]) {
        (lines[(true, y)] ??= []).add((rect.left, rect.right, index));
      }
      for (final x in [rect.left, rect.right]) {
        (lines[(false, x)] ??= []).add((rect.top, rect.bottom, index));
      }
    }
    final gaps = <(bool, double), List<(double, double)>>{};
    for (final door in _doors) {
      final point = door.def.point;
      final half = door.def.width / 2;
      final horizontal = _sharedEdgeIsHorizontal(door);
      final key = horizontal ? (true, point.dy) : (false, point.dx);
      final along = horizontal ? point.dx : point.dy;
      (gaps[key] ??= []).add((along - half, along + half));
    }
    final windows = <(bool, double), List<(double, double)>>{};
    for (final window in _plan.windows) {
      final horizontal = window.a.dy == window.b.dy;
      final key = horizontal ? (true, window.a.dy) : (false, window.a.dx);
      final from = horizontal ? window.a.dx : window.a.dy;
      final to = horizontal ? window.b.dx : window.b.dy;
      (windows[key] ??= []).add((math.min(from, to), math.max(from, to)));
    }

    final keys = lines.keys.toList()
      ..sort((a, b) {
        final byAxis = (a.$1 ? 0 : 1).compareTo(b.$1 ? 0 : 1);
        return byAxis != 0 ? byAxis : a.$2.compareTo(b.$2);
      });
    final result = <OfficeWallSegment>[];
    for (final key in keys) {
      final horizontal = key.$1;
      final edges = lines[key]!;
      final keyGaps = gaps[key] ?? const <(double, double)>[];
      final keyWindows = windows[key] ?? const <(double, double)>[];
      final breaks = <double>{
        for (final edge in edges) ...[edge.$1, edge.$2],
        for (final gap in keyGaps) ...[gap.$1, gap.$2],
        for (final window in keyWindows) ...[window.$1, window.$2],
      }.toList()..sort();

      final line = <OfficeWallSegment>[];
      for (var index = 0; index + 1 < breaks.length; index++) {
        final from = breaks[index];
        final to = breaks[index + 1];
        final mid = (from + to) / 2;
        final owners = {
          for (final edge in edges)
            if (edge.$1 <= mid && mid <= edge.$2) edge.$3,
        };
        if (owners.isEmpty) continue;
        if (keyGaps.any((gap) => gap.$1 <= mid && mid <= gap.$2)) continue;
        final glass = owners.any((owner) => _areas[owner].def.glassWalls);
        final kind =
            owners.length == 1 &&
                keyWindows.any((w) => w.$1 <= mid && mid <= w.$2)
            ? OfficeWallKind.window
            : glass
            ? OfficeWallKind.glass
            : OfficeWallKind.solid;
        final a = horizontal ? Offset(from, key.$2) : Offset(key.$2, from);
        final b = horizontal ? Offset(to, key.$2) : Offset(key.$2, to);
        if (line.isNotEmpty && line.last.kind == kind && line.last.b == a) {
          line[line.length - 1] = OfficeWallSegment(line.last.a, b, kind);
        } else {
          line.add(OfficeWallSegment(a, b, kind));
        }
      }
      result.addAll(line);
    }
    return result;
  }

  static bool _sharedEdgeIsHorizontal(_Door door) {
    final a = _areas[door.a].rect;
    final b = _areas[door.b].rect;
    return a.bottom == b.top || a.top == b.bottom;
  }

  static Offset _projectPin(OfficeProjection projection, Rect room) =>
      projection.toScreen(room.center.dx, room.center.dy, _pinHeight);

  static Rect _projectedBounds(OfficeProjection projection) {
    final points = [
      for (final area in _areas)
        for (final corner in [
          area.rect.topLeft,
          area.rect.topRight,
          area.rect.bottomLeft,
          area.rect.bottomRight,
        ])
          for (final height in [0.0, wallHeight])
            projection.toScreen(corner.dx, corner.dy, height),
      for (final room in _zones.values) _projectPin(projection, room),
    ];
    final xs = points.map((point) => point.dx);
    final ys = points.map((point) => point.dy);
    return Rect.fromLTRB(
      xs.reduce(math.min),
      ys.reduce(math.min),
      xs.reduce(math.max),
      ys.reduce(math.max),
    );
  }
}

class _Area {
  _Area(this.def) : rect = def.rect;

  final OfficeRoomDef def;
  final Rect rect;

  bool containsInterior(Offset point) =>
      point.dx > rect.left &&
      point.dx < rect.right &&
      point.dy > rect.top &&
      point.dy < rect.bottom;
}

class _Door {
  const _Door(this.index, this.def, this.a, this.b);

  final int index;
  final OfficeDoorDef def;
  final int a;
  final int b;
}

/// Returns the point at fraction [t] of the route's total grid-space length.
Offset pointOnRoute(List<Offset> route, double t) {
  if (route.isEmpty) throw ArgumentError.value(route, 'route', 'Empty route');
  final fraction = t.clamp(0.0, 1.0);
  if (fraction == 0) return route.first;
  if (fraction == 1) return route.last;

  final lengths = [
    for (var index = 1; index < route.length; index++)
      (route[index] - route[index - 1]).distance,
  ];
  var remaining = lengths.fold(0.0, (sum, length) => sum + length) * fraction;
  for (var index = 0; index < lengths.length; index++) {
    final length = lengths[index];
    if (length > 0 && remaining <= length) {
      return Offset.lerp(route[index], route[index + 1], remaining / length)!;
    }
    remaining -= length;
  }
  return route.last;
}
