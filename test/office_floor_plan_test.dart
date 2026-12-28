import 'dart:math' as math;
import 'dart:ui' show Offset, Rect, Size;

import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/presentation/furniture/office_furniture_kind.dart';
import 'package:muop_agent/features/office_map/presentation/office_floor_plan.dart';
import 'package:muop_agent/features/office_map/presentation/office_layout.dart';

const _eps = 1e-6;

void main() {
  final layout = OfficeLayout();
  const plan = kOfficeFloorPlan;
  final rooms = plan.rooms;
  final areas = plan.areas;
  final byId = {for (final area in areas) area.id: area};

  Rect rectOf(String id) => byId[id]!.rect;

  bool covers(Rect rect, Rect inner) =>
      inner.left >= rect.left - _eps &&
      inner.top >= rect.top - _eps &&
      inner.right <= rect.right + _eps &&
      inner.bottom <= rect.bottom + _eps;

  OfficeRoomDef roomOfItem(OfficeFurniture item) => rooms.singleWhere(
    (room) => room.rect.contains(Offset(item.gx, item.gy)),
    orElse: () => throw StateError('Nội thất ngoài mọi phòng: ${item.kind}'),
  );

  group('dữ liệu mặt bằng', () {
    test('có ít nhất 12 phòng, 150 món nội thất, id không trùng', () {
      expect(rooms.length, greaterThanOrEqualTo(12));
      expect(kOfficeFurniture.length, greaterThanOrEqualTo(150));
      expect(areas.map((area) => area.id).toSet(), hasLength(areas.length));
      expect(plan.corridors.every((hall) => hall.isHall), isTrue);
      expect(rooms.any((room) => room.isHall), isFalse);
      expect(layout.rooms, same(rooms));
      expect(layout.furniture, same(kOfficeFurniture));
      expect(layout.doors, same(plan.doors));
      expect(layout.windows, same(plan.windows));
    });

    test('các rect phòng và hành lang không chồng nhau', () {
      for (var i = 0; i < areas.length; i++) {
        for (var j = i + 1; j < areas.length; j++) {
          expect(
            areas[i].rect.overlaps(areas[j].rect),
            isFalse,
            reason: '${areas[i].id} và ${areas[j].id}',
          );
        }
      }
    });

    test('mọi khu vực nằm trong khung 32 x 24 và ngoài vùng khuyết', () {
      for (final area in areas) {
        expect(
          covers(OfficeFloorPlan.frame, area.rect),
          isTrue,
          reason: area.id,
        );
        expect(
          area.rect.overlaps(OfficeFloorPlan.notch),
          isFalse,
          reason: area.id,
        );
      }
      // Sàn lấp kín chữ L: tổng diện tích bằng khung trừ vùng khuyết.
      final area = areas.fold<double>(
        0,
        (sum, a) => sum + a.rect.width * a.rect.height,
      );
      expect(
        area,
        OfficeFloorPlan.frame.width * OfficeFloorPlan.frame.height -
            OfficeFloorPlan.notch.width * OfficeFloorPlan.notch.height,
      );
    });

    test('mỗi OfficeZone gán đúng một phòng và khớp zoneRect', () {
      expect(OfficeZone.values, hasLength(7));
      for (final zone in OfficeZone.values) {
        final owners = rooms.where((room) => room.zone == zone).toList();
        expect(owners, hasLength(1), reason: zone.name);
        expect(layout.zoneRect(zone), owners.single.rect);
      }
      expect(layout.zones.keys, unorderedEquals(OfficeZone.values));
      final loungeRoom = rooms.singleWhere((room) => room.id == 'pantry');
      expect(loungeRoom.zone, OfficeZone.lounge);
      expect(loungeRoom.kind, OfficeRoomKind.lounge);
      expect(loungeRoom.floor, OfficeFloorMaterial.wood);
      expect(loungeRoom.label, 'Phòng giải trí');
    });

    test('cửa nằm trên cạnh chung của hai khu vực liền kề', () {
      for (final door in plan.doors) {
        final a = rectOf(door.roomA);
        final b = rectOf(door.roomB);
        final point = door.point;
        final horizontal = a.bottom == b.top || a.top == b.bottom;
        final vertical = a.right == b.left || a.left == b.right;
        expect(horizontal != vertical, isTrue, reason: door.roomA);
        final half = door.width / 2;
        if (horizontal) {
          final line = a.bottom == b.top ? a.bottom : a.top;
          expect(point.dy, line);
          final from = math.max(a.left, b.left);
          final to = math.min(a.right, b.right);
          expect(point.dx - half, greaterThanOrEqualTo(from));
          expect(point.dx + half, lessThanOrEqualTo(to));
        } else {
          final line = a.right == b.left ? a.right : a.left;
          expect(point.dx, line);
          final from = math.max(a.top, b.top);
          final to = math.min(a.bottom, b.bottom);
          expect(point.dy - half, greaterThanOrEqualTo(from));
          expect(point.dy + half, lessThanOrEqualTo(to));
        }
      }
    });

    test('mọi phòng có cửa và đến được từ sảnh chờ qua cửa', () {
      final reception = rooms.singleWhere(
        (room) => room.kind == OfficeRoomKind.reception,
      );
      final reached = {reception.id};
      final queue = [reception.id];
      while (queue.isNotEmpty) {
        final current = queue.removeLast();
        for (final door in plan.doors) {
          final next = door.roomA == current
              ? door.roomB
              : door.roomB == current
              ? door.roomA
              : null;
          if (next != null && reached.add(next)) queue.add(next);
        }
      }
      for (final area in areas) {
        expect(reached, contains(area.id), reason: area.id);
      }
      for (final room in rooms) {
        expect(
          plan.doors.any((d) => d.roomA == room.id || d.roomB == room.id),
          isTrue,
          reason: room.id,
        );
      }
    });

    test('mỗi cửa sổ nằm trên tường ngoài', () {
      for (final window in plan.windows) {
        final mid = Offset.lerp(window.a, window.b, 0.5)!;
        final wall = layout.walls.where((w) => _onSegment(mid, w)).toList();
        expect(wall, isNotEmpty, reason: '$mid');
        expect(wall.single.kind, OfficeWallKind.window, reason: '$mid');
      }
    });
  });

  group('tường', () {
    test('tường thẳng trục, không trùng lặp, đủ ba loại', () {
      final walls = layout.walls;
      expect(walls, isNotEmpty);
      for (final wall in walls) {
        expect(wall.a.dx == wall.b.dx || wall.a.dy == wall.b.dy, isTrue);
        expect(wall.length, greaterThan(0));
        expect(
          covers(OfficeFloorPlan.frame, Rect.fromPoints(wall.a, wall.b)),
          isTrue,
        );
      }
      for (var i = 0; i < walls.length; i++) {
        for (var j = i + 1; j < walls.length; j++) {
          final a = walls[i];
          final b = walls[j];
          if (a.isHorizontal != b.isHorizontal) continue;
          final overlap = a.isHorizontal
              ? a.a.dy == b.a.dy &&
                    math.min(a.b.dx, b.b.dx) > math.max(a.a.dx, b.a.dx)
              : a.a.dx == b.a.dx &&
                    math.min(a.b.dy, b.b.dy) > math.max(a.a.dy, b.a.dy);
          expect(overlap, isFalse, reason: '${a.a}-${a.b} và ${b.a}-${b.b}');
        }
      }
      expect(
        walls.map((wall) => wall.kind).toSet(),
        containsAll(OfficeWallKind.values),
      );
    });

    test('mọi cửa là khoảng hở trên tường, tường kính ở phòng kính', () {
      for (final door in plan.doors) {
        final half = door.width / 2;
        for (final offset in [-half + 0.05, 0.0, half - 0.05]) {
          final a = rectOf(door.roomA);
          final b = rectOf(door.roomB);
          final horizontal = a.bottom == b.top || a.top == b.bottom;
          final probe = horizontal
              ? door.point + Offset(offset, 0)
              : door.point + Offset(0, offset);
          expect(
            layout.walls.any((wall) => _onSegment(probe, wall)),
            isFalse,
            reason: '${door.roomA}-${door.roomB} $probe',
          );
        }
      }
      final manager = rectOf('manager');
      final mid = Offset(manager.left, manager.center.dy);
      final wall = layout.walls.singleWhere((w) => _onSegment(mid, w));
      expect(wall.kind, OfficeWallKind.glass);
      final qc = rectOf('qc');
      final qcWall = layout.walls.singleWhere(
        (w) => _onSegment(Offset(qc.left, 6), w),
      );
      expect(qcWall.kind, OfficeWallKind.solid);
    });

    test('mỗi cạnh phòng được tường hoặc cửa che kín', () {
      // Tổng chiều dài tường + khe cửa bằng tổng chu vi các cạnh duy nhất.
      final unique = <String, double>{};
      for (final area in areas) {
        final r = area.rect;
        for (final edge in [
          ('h', r.top, r.left, r.right),
          ('h', r.bottom, r.left, r.right),
          ('v', r.left, r.top, r.bottom),
          ('v', r.right, r.top, r.bottom),
        ]) {
          for (var s = edge.$3; s < edge.$4; s += 0.5) {
            unique['${edge.$1}${edge.$2}@$s'] = 0.5;
          }
        }
      }
      final doorLength = plan.doors.fold<double>(0, (sum, d) => sum + d.width);
      final wallLength = layout.walls.fold<double>(0, (s, w) => s + w.length);
      expect(
        wallLength + doorLength,
        closeTo(unique.values.fold<double>(0, (a, b) => a + b), _eps),
      );
    });
  });

  group('nội thất', () {
    test('mỗi món nằm trọn trong một phòng', () {
      for (final item in kOfficeFurniture) {
        final room = roomOfItem(item);
        expect(
          covers(room.rect, item.footprint),
          isTrue,
          reason: '${item.kind.name} ${item.gx},${item.gy} trong ${room.id}',
        );
      }
    });

    test('footprint không chồng nhau trừ tấm thảm trải sàn', () {
      final solid = [
        for (final item in kOfficeFurniture)
          if (!item.kind.isFloorDecal) item,
      ];
      for (var i = 0; i < solid.length; i++) {
        for (var j = i + 1; j < solid.length; j++) {
          final a = solid[i].footprint;
          final b = solid[j].footprint;
          final overlap =
              math.min(a.right, b.right) - math.max(a.left, b.left) > _eps &&
              math.min(a.bottom, b.bottom) - math.max(a.top, b.top) > _eps;
          expect(
            overlap,
            isFalse,
            reason:
                '${solid[i].kind.name}@${solid[i].gx},${solid[i].gy} chồng '
                '${solid[j].kind.name}@${solid[j].gx},${solid[j].gy}',
          );
        }
      }
    });

    test('đồ gắn tường nằm sát một cạnh tường của phòng', () {
      final mounted = kOfficeFurniture.where((i) => i.kind.isWallMounted);
      expect(mounted, isNotEmpty);
      for (final item in mounted) {
        final room = roomOfItem(item).rect;
        final f = item.footprint;
        final touches =
            (f.left - room.left).abs() < _eps ||
            (f.right - room.right).abs() < _eps ||
            (f.top - room.top).abs() < _eps ||
            (f.bottom - room.bottom).abs() < _eps;
        expect(touches, isTrue, reason: '${item.kind.name} $f');
      }
    });

    test('cửa không bị nội thất chắn', () {
      for (final door in plan.doors) {
        final a = rectOf(door.roomA);
        final b = rectOf(door.roomB);
        final horizontal = a.bottom == b.top || a.top == b.bottom;
        final half = door.width / 2;
        final span = horizontal
            ? Rect.fromLTRB(
                door.point.dx - half,
                door.point.dy - 0.9,
                door.point.dx + half,
                door.point.dy + 0.9,
              )
            : Rect.fromLTRB(
                door.point.dx - 0.9,
                door.point.dy - half,
                door.point.dx + 0.9,
                door.point.dy + half,
              );
        for (final item in kOfficeFurniture) {
          if (item.kind.isFloorDecal) continue;
          final f = item.footprint;
          final overlap =
              math.min(f.right, span.right) - math.max(f.left, span.left) >
                  _eps &&
              math.min(f.bottom, span.bottom) - math.max(f.top, span.top) >
                  _eps;
          expect(
            overlap,
            isFalse,
            reason:
                '${item.kind.name}@${item.gx},${item.gy} chắn cửa '
                '${door.roomA}-${door.roomB}',
          );
        }
      }
    });

    test('12 deskSlots là seatPoint của 12 workDesk trong khu lập trình', () {
      final open = rectOf('open_plan');
      final desks = kOfficeFurniture
          .where(
            (i) =>
                i.kind == OfficeFurnitureKind.workDesk &&
                open.contains(Offset(i.gx, i.gy)),
          )
          .toList();
      expect(desks, hasLength(kMaxDesks));
      expect(layout.deskSlots, hasLength(kMaxDesks));
      for (final (index, slot) in layout.deskSlots.indexed) {
        expect(slot.index, index);
        expect(slot.gridPoint, desks[index].seatPoint);
        expect(open.contains(slot.gridPoint), isTrue);
        expect(desks[index].quarterTurns.isEven, isTrue);
        expect(
          slot.facing,
          desks[index].quarterTurns == 0
              ? DeskFacing.negativeY
              : DeskFacing.positiveY,
        );
      }
      expect(layout.deskSlots.map((s) => s.gridPoint).toSet(), hasLength(12));
    });

    test('12 qcSeats và 12 docsSeats nằm trong phòng của chúng', () {
      for (final (zone, seats, kind) in [
        (OfficeZone.qcRoom, layout.qcSeats, OfficeFurnitureKind.labBench),
        (
          OfficeZone.docsRoom,
          layout.docsSeats,
          OfficeFurnitureKind.officeChair,
        ),
      ]) {
        final room = layout.zoneRect(zone);
        expect(seats, hasLength(kMaxDesks), reason: zone.name);
        expect(seats.toSet(), hasLength(kMaxDesks));
        final expected = [
          for (final item in kOfficeFurniture)
            if (item.kind == kind && room.contains(Offset(item.gx, item.gy)))
              item.seatPoint,
        ];
        expect(seats, expected);
        for (final seat in seats) {
          expect(room.contains(seat), isTrue, reason: '${zone.name} $seat');
        }
      }
    });

    test('managerSeat là seatPoint của managerDesk', () {
      final desk = kOfficeFurniture.singleWhere(
        (i) => i.kind == OfficeFurnitureKind.managerDesk,
      );
      expect(layout.managerSeat, desk.seatPoint);
      expect(
        layout.zoneRect(OfficeZone.managerRoom).contains(desk.seatPoint!),
        isTrue,
      );
    });

    test('điểm đứng của sảnh chờ và phòng họp không nằm trong đồ đạc', () {
      for (final zone in [OfficeZone.lobby, OfficeZone.meetingRoom]) {
        final point = layout.anchorOf(zone);
        expect(layout.zoneRect(zone).contains(point), isTrue);
        for (final item in kOfficeFurniture) {
          if (item.kind.isFloorDecal) continue;
          expect(
            item.footprint.inflate(0.3).contains(point),
            isFalse,
            reason: '${zone.name} đứng trong ${item.kind.name}',
          );
        }
      }
      expect(layout.lobbyStandingPoint, layout.anchorOf(OfficeZone.lobby));
    });

    test('phòng giải trí có đủ 3 khu (xem phim, cà phê, trò chuyện) và không chồng footprint', () {
      final loungeRoom = rooms.singleWhere(
        (room) => room.zone == OfficeZone.lounge,
      );
      final rect = loungeRoom.rect;
      final loungeItems = [
        for (final item in kOfficeFurniture)
          if (rect.contains(Offset(item.gx, item.gy))) item,
      ];
      List<OfficeFurniture> ofKind(OfficeFurnitureKind kind) => [
        for (final item in loungeItems)
          if (item.kind == kind) item,
      ];

      // Khu xem phim: wallTv tường bắc, 2 sofa song song 2.4x1.0, 2 armchair, coffeeTable, rug.
      final tvs = ofKind(OfficeFurnitureKind.wallTv);
      expect(tvs, hasLength(1));
      expect(tvs.single.footprint.top, closeTo(rect.top, _eps));
      final sofas = ofKind(OfficeFurnitureKind.sofa);
      expect(sofas, hasLength(2));
      for (final sofa in sofas) {
        expect(sofa.size, const Size(2.4, 1.0));
        expect(sofa.quarterTurns, 2);
      }
      expect(ofKind(OfficeFurnitureKind.armchair), hasLength(2));
      expect(ofKind(OfficeFurnitureKind.coffeeTable), isNotEmpty);
      expect(ofKind(OfficeFurnitureKind.rug), isNotEmpty);

      // Khu cà phê: kitchenCounter, coffeeMachine riêng cạnh quầy, fridge, vendingMachine, waterCooler.
      expect(ofKind(OfficeFurnitureKind.kitchenCounter), isNotEmpty);
      expect(ofKind(OfficeFurnitureKind.coffeeMachine), hasLength(1));
      expect(ofKind(OfficeFurnitureKind.fridge), isNotEmpty);
      expect(ofKind(OfficeFurnitureKind.vendingMachine), isNotEmpty);
      expect(ofKind(OfficeFurnitureKind.waterCooler), isNotEmpty);

      // Khu trò chuyện: 2 roundTable và cây xanh.
      expect(ofKind(OfficeFurnitureKind.roundTable), hasLength(2));
      final plants = [
        ...ofKind(OfficeFurnitureKind.plantLarge),
        ...ofKind(OfficeFurnitureKind.plantSmall),
      ];
      expect(plants.length, greaterThanOrEqualTo(2));

      // Kiểm tra riêng mọi đồ đặc trong phòng giải trí không chồng footprint.
      final solid = [
        for (final item in loungeItems)
          if (!item.kind.isFloorDecal) item,
      ];
      for (var i = 0; i < solid.length; i++) {
        expect(covers(rect, solid[i].footprint), isTrue);
        for (var j = i + 1; j < solid.length; j++) {
          final a = solid[i].footprint;
          final b = solid[j].footprint;
          final overlap =
              math.min(a.right, b.right) - math.max(a.left, b.left) > _eps &&
              math.min(a.bottom, b.bottom) - math.max(a.top, b.top) > _eps;
          expect(
            overlap,
            isFalse,
            reason:
                '${solid[i].kind.name}@${solid[i].gx},${solid[i].gy} chồng '
                '${solid[j].kind.name}@${solid[j].gx},${solid[j].gy}',
          );
        }
      }
    });
  });

  group('định tuyến', () {
    List<Rect> walkable() => [for (final area in areas) area.rect];

    test('roomOf trả đúng phòng cho mọi anchor', () {
      for (final zone in OfficeZone.values) {
        expect(layout.roomOf(layout.anchorOf(zone)).zone, zone);
      }
      expect(layout.roomOf(const Offset(10, 8)).id, 'hall_main');
      expect(layout.roomOf(const Offset(8, 20)).id, 'hall_side');
      expect(() => layout.roomOf(const Offset(30, 20)), throwsArgumentError);
    });

    test('route giữa mọi cặp zone chỉ băng tường tại cửa, qua hành lang', () {
      for (final from in OfficeZone.values) {
        for (final to in OfficeZone.values) {
          final start = layout.anchorOf(from);
          final end = layout.anchorOf(to);
          final route = layout.route(start, end);
          expect(route.first, start);
          expect(route.last, end);
          expect(layout.route(start, end), route, reason: 'xác định');
          expect(layout.route(end, start), route.reversed.toList());
          _expectNoWallCrossing(layout, route);
          for (final point in route) {
            expect(
              walkable().any((rect) => rect.contains(point)),
              isTrue,
              reason: '$point ngoài vùng đi được (${from.name}→${to.name})',
            );
          }
          if (from != to) {
            expect(
              route.any(
                (p) => layout.corridors.any((rect) => _closedContains(rect, p)),
              ),
              isTrue,
              reason: '${from.name}→${to.name} không qua hành lang',
            );
            final fromRoom = layout.roomOf(start).id;
            final toRoom = layout.roomOf(end).id;
            for (final room in [fromRoom, toRoom]) {
              expect(
                plan.doors.any(
                  (door) =>
                      (door.roomA == room || door.roomB == room) &&
                      route.contains(door.point),
                ),
                isTrue,
                reason: '${from.name}→${to.name} không qua cửa của $room',
              );
            }
          }
        }
      }
    });

    test(
      'route giữa ghế và điểm đứng trong phòng khác nhau không băng tường',
      () {
        final points = [
          ...layout.deskSlots.map((s) => s.gridPoint),
          ...layout.qcSeats,
          ...layout.docsSeats,
          layout.managerSeat,
          layout.lobbyStandingPoint,
          layout.anchorOf(OfficeZone.meetingRoom),
          for (final room in rooms) room.rect.center,
          for (final hall in plan.corridors) hall.rect.center,
        ];
        for (var i = 0; i < points.length; i += 3) {
          for (var j = 0; j < points.length; j += 4) {
            final route = layout.route(points[i], points[j]);
            expect(route.first, points[i]);
            expect(route.last, points[j]);
            _expectNoWallCrossing(layout, route);
          }
        }
      },
    );

    test('route bắt đầu từ cửa hoặc giữa hành lang', () {
      final door = layout.doorPoint(OfficeZone.lobby);
      expect(
        layout.corridors.any((rect) => _closedContains(rect, door)),
        isTrue,
      );
      final end = layout.managerSeat;
      final route = layout.route(door, end);
      expect(route.first, door);
      _expectNoWallCrossing(layout, route);
      final hallPoint = Offset.lerp(route[1], route[2], 0.5)!;
      expect(
        layout.corridors.any((rect) => _closedContains(rect, hallPoint)),
        isTrue,
      );
      final redirected = layout.route(hallPoint, end);
      expect(redirected.first, hallPoint);
      expect(redirected.last, end);
      _expectNoWallCrossing(layout, redirected);
      for (final zone in OfficeZone.values) {
        final p = layout.doorPoint(zone);
        expect(layout.route(p, layout.anchorOf(zone)).first, p);
        _expectNoWallCrossing(layout, layout.route(p, layout.anchorOf(zone)));
      }
    });

    test('doorPoint là cửa khai báo của phòng', () {
      for (final zone in OfficeZone.values) {
        final room = layout.rooms.singleWhere((r) => r.zone == zone);
        expect(
          plan.doors.any(
            (d) =>
                (d.roomA == room.id || d.roomB == room.id) &&
                d.point == layout.doorPoint(zone),
          ),
          isTrue,
          reason: zone.name,
        );
      }
    });

    test('screenBounds chứa mọi góc sàn, đỉnh tường và anchor', () {
      final bounds = layout.screenBounds;
      for (final area in areas) {
        for (final corner in [
          area.rect.topLeft,
          area.rect.topRight,
          area.rect.bottomLeft,
          area.rect.bottomRight,
        ]) {
          for (final height in [0.0, OfficeLayout.wallHeight]) {
            expect(
              _closedContains(
                bounds,
                layout.projection.toScreen(corner.dx, corner.dy, height),
              ),
              isTrue,
              reason: '${area.id} $corner',
            );
          }
        }
      }
      for (final wall in layout.walls) {
        for (final end in [wall.a, wall.b]) {
          expect(
            _closedContains(
              bounds,
              layout.projection.toScreen(
                end.dx,
                end.dy,
                OfficeLayout.wallHeight,
              ),
            ),
            isTrue,
          );
        }
      }
      for (final zone in OfficeZone.values) {
        final anchor = layout.anchorOf(zone);
        expect(
          _closedContains(
            bounds,
            layout.projection.toScreen(anchor.dx, anchor.dy),
          ),
          isTrue,
        );
        expect(_closedContains(bounds, layout.pinAnchor(zone)), isTrue);
      }
    });
  });
}

/// `Rect.contains` loại cạnh phải và cạnh dưới; hàm này tính cả bốn cạnh.
bool _closedContains(Rect rect, Offset p) =>
    p.dx >= rect.left - _eps &&
    p.dx <= rect.right + _eps &&
    p.dy >= rect.top - _eps &&
    p.dy <= rect.bottom + _eps;

bool _onSegment(Offset p, OfficeWallSegment wall) {
  final minX = math.min(wall.a.dx, wall.b.dx);
  final maxX = math.max(wall.a.dx, wall.b.dx);
  final minY = math.min(wall.a.dy, wall.b.dy);
  final maxY = math.max(wall.a.dy, wall.b.dy);
  return p.dx >= minX - _eps &&
      p.dx <= maxX + _eps &&
      p.dy >= minY - _eps &&
      p.dy <= maxY + _eps;
}

/// Mọi đoạn của [route] không được chạm bất kỳ đoạn tường nào: tường đã chừa
/// khoảng hở cửa, nên đi qua cửa thì không giao với tường.
void _expectNoWallCrossing(OfficeLayout layout, List<Offset> route) {
  for (var index = 0; index + 1 < route.length; index++) {
    final start = route[index];
    final end = route[index + 1];
    for (final wall in layout.walls) {
      expect(
        _segmentsTouch(start, end, wall.a, wall.b),
        isFalse,
        reason: 'Đoạn $start→$end chạm tường ${wall.a}-${wall.b}',
      );
    }
  }
}

double _cross(Offset o, Offset a, Offset b) =>
    (a.dx - o.dx) * (b.dy - o.dy) - (a.dy - o.dy) * (b.dx - o.dx);

bool _inBox(Offset p, Offset a, Offset b) =>
    p.dx >= math.min(a.dx, b.dx) - _eps &&
    p.dx <= math.max(a.dx, b.dx) + _eps &&
    p.dy >= math.min(a.dy, b.dy) - _eps &&
    p.dy <= math.max(a.dy, b.dy) + _eps;

bool _segmentsTouch(Offset a, Offset b, Offset c, Offset d) {
  final d1 = _cross(c, d, a);
  final d2 = _cross(c, d, b);
  final d3 = _cross(a, b, c);
  final d4 = _cross(a, b, d);
  if (((d1 > _eps && d2 < -_eps) || (d1 < -_eps && d2 > _eps)) &&
      ((d3 > _eps && d4 < -_eps) || (d3 < -_eps && d4 > _eps))) {
    return true;
  }
  if (d1.abs() <= _eps && _inBox(a, c, d)) return true;
  if (d2.abs() <= _eps && _inBox(b, c, d)) return true;
  if (d3.abs() <= _eps && _inBox(c, a, b)) return true;
  if (d4.abs() <= _eps && _inBox(d, a, b)) return true;
  return false;
}
