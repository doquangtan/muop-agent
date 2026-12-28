import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/presentation/furniture/office_furniture_kind.dart';
import 'package:muop_agent/features/office_map/presentation/office_layout.dart';

void main() {
  final layout = OfficeLayout();

  test('projection is 2:1 and inverts floor points', () {
    for (final projection in [
      layout.projection,
      const OfficeProjection(tileWidth: 80),
    ]) {
      expect(projection.tileWidth, 2 * projection.tileHeight);
      expect(
        projection.toScreen(1, 0),
        Offset(projection.tileWidth / 2, projection.tileHeight / 2),
      );
      for (final point in [
        Offset.zero,
        const Offset(2, 5),
        const Offset(-3.5, 0.25),
        const Offset(12.75, -1.5),
      ]) {
        expect(
          projection.toGrid(projection.toScreen(point.dx, point.dy)),
          point,
        );
      }
      expect(projection.toScreen(2, 5, 1).dx, projection.toScreen(2, 5).dx);
      expect(
        projection.toScreen(2, 5, 1).dy,
        projection.toScreen(2, 5).dy - projection.tileHeight,
      );
    }
  });

  test('room rectangles do not overlap and contain their anchors', () {
    final zones = OfficeZone.values;
    expect(zones, hasLength(7));
    expect(layout.zones.keys, unorderedEquals(zones));
    for (var index = 0; index < zones.length; index++) {
      final zone = zones[index];
      final rect = layout.zoneRect(zone);
      expect(rect.contains(layout.anchorOf(zone)), isTrue, reason: zone.name);
      for (final other in zones.skip(index + 1)) {
        expect(
          rect.overlaps(layout.zoneRect(other)),
          isFalse,
          reason: '${zone.name} and ${other.name}',
        );
      }
    }
    expect(layout.anchorOf(OfficeZone.managerRoom), layout.managerSeat);
    expect(layout.anchorOf(OfficeZone.lobby), layout.lobbyStandingPoint);
    final loungeRect = layout.zoneRect(OfficeZone.lounge);
    final spots = layout.loungeSpots;
    final loungeAnchors = [
      for (var i = 0; i < kLoungeCapacity; i++)
        layout.anchorOf(OfficeZone.lounge, slot: i),
    ];
    for (final (i, point) in loungeAnchors.indexed) {
      expect(loungeRect.contains(point), isTrue);
      expect(point, spots[i % spots.length].point);
    }
    expect(loungeAnchors.toSet(), hasLength(kLoungeCapacity));
    expect(layout.anchorOf(OfficeZone.lounge), spots.first.point);
    expect(
      layout.anchorOf(OfficeZone.lounge, slot: -1),
      spots[(-1) % spots.length].point,
    );
    expect(
      layout.anchorOf(OfficeZone.lounge, slot: spots.length + 3),
      spots[3].point,
    );
    final seatsByZone = {
      OfficeZone.codingFloor: layout.deskSlots
          .map((slot) => slot.gridPoint)
          .toList(),
      OfficeZone.qcRoom: layout.qcSeats,
      OfficeZone.docsRoom: layout.docsSeats,
    };
    for (final entry in seatsByZone.entries) {
      expect(entry.value.toSet(), hasLength(kMaxDesks));
      for (final (index, point) in entry.value.indexed) {
        expect(layout.anchorOf(entry.key, slot: index), point);
        expect(layout.zoneRect(entry.key).contains(point), isTrue);
      }
    }
  });

  test('coding floor has 12 indexed desks in three clusters of four', () {
    expect(layout.deskSlots, hasLength(12));
    final clusters = <int, List<DeskSlot>>{};
    for (final (index, desk) in layout.deskSlots.indexed) {
      expect(desk.index, index);
      (clusters[index ~/ 4] ??= []).add(desk);
    }
    expect(clusters, hasLength(3));
    final spans = <(double, double)>[];
    for (final cluster in clusters.values) {
      expect(cluster, hasLength(4));
      // Mỗi cụm có hai hàng đối mặt nhau qua vách ngăn.
      expect(cluster.map((d) => d.gridPoint.dy).toSet(), hasLength(2));
      expect(
        cluster.where((d) => d.facing == DeskFacing.negativeY),
        hasLength(2),
      );
      final xs = cluster.map((d) => d.gridPoint.dx);
      spans.add((xs.reduce(math.min), xs.reduce(math.max)));
    }
    for (var i = 0; i < spans.length - 1; i++) {
      expect(spans[i].$2, lessThan(spans[i + 1].$1));
    }
  });

  test('lobby to the last desk uses both doors and avoids walls', () {
    final start = layout.anchorOf(OfficeZone.lobby);
    final end = layout.anchorOf(OfficeZone.codingFloor, slot: kMaxDesks - 1);
    final route = layout.route(start, end);

    expect(route.first, start);
    expect(route.last, end);
    expect(route, contains(layout.doorPoint(OfficeZone.lobby)));
    expect(_usesDoorOf(layout, route, OfficeZone.codingFloor), isTrue);
    expect(layout.route(start, end), route);
    expect(layout.route(end, start), route.reversed.toList());
    expect(layout.route(start, start), [start]);
    _expectNoWallCrossing(layout, route);
  });

  test('routes between all room anchors cross walls only at their doors', () {
    for (final from in OfficeZone.values) {
      for (final to in OfficeZone.values) {
        final start = layout.anchorOf(from);
        final end = layout.anchorOf(to);
        final route = layout.route(start, end);
        expect(route.first, start);
        expect(route.last, end);
        if (from != to) {
          expect(_usesDoorOf(layout, route, from), isTrue, reason: from.name);
          expect(_usesDoorOf(layout, route, to), isTrue, reason: to.name);
        }
        _expectNoWallCrossing(layout, route);
      }
    }
  });

  test('a route can start at a door or mid-walk in a hall', () {
    final door = layout.doorPoint(OfficeZone.lobby);
    final end = layout.anchorOf(OfficeZone.managerRoom);
    final route = layout.route(door, end);

    expect(route.first, door);
    final hallPoint = Offset.lerp(route[1], route[2], 0.5)!;
    expect(
      layout.corridors.any(
        (rect) =>
            hallPoint.dx >= rect.left &&
            hallPoint.dx <= rect.right &&
            hallPoint.dy >= rect.top &&
            hallPoint.dy <= rect.bottom,
      ),
      isTrue,
    );
    final redirected = layout.route(hallPoint, layout.managerSeat);
    expect(redirected.first, hallPoint);
    expect(redirected.last, layout.managerSeat);
    _expectNoWallCrossing(layout, redirected);

    final nearDoor = Offset(door.dx - 0.5, door.dy);
    expect(layout.route(nearDoor, door), [nearDoor, door]);
  });

  test('pointOnRoute uses total arc length and clamps t', () {
    const route = [Offset.zero, Offset(3, 0), Offset(3, 0), Offset(3, 5)];
    expect(pointOnRoute(route, 0), route.first);
    expect(pointOnRoute(route, 1), route.last);
    expect(
      (pointOnRoute(route, 0.5) - const Offset(3, 1)).distance,
      lessThan(1e-9),
    );
    expect(pointOnRoute(route, -1), route.first);
    expect(pointOnRoute(route, 2), route.last);
    expect(pointOnRoute([route.first], 0.5), route.first);
  });

  test('screen bounds include all projected anchors, seats and pins', () {
    for (final zone in OfficeZone.values) {
      final anchor = layout.anchorOf(zone);
      expect(
        layout.screenBounds.contains(
          layout.projection.toScreen(anchor.dx, anchor.dy),
        ),
        isTrue,
      );
      expect(layout.screenBounds.contains(layout.pinAnchor(zone)), isTrue);
    }
    for (final point in [
      ...layout.deskSlots.map((desk) => desk.gridPoint),
      ...layout.qcSeats,
      ...layout.docsSeats,
      ...layout.loungeSpots.map((spot) => spot.point),
    ]) {
      expect(
        layout.screenBounds.contains(
          layout.projection.toScreen(point.dx, point.dy),
        ),
        isTrue,
      );
    }
  });

  group('loungeSpots', () {
    test(
      'đủ số lượng theo từng hoạt động, bất biến, xác định và id duy nhất',
      () {
        final spots = layout.loungeSpots;
        expect(spots.length, greaterThanOrEqualTo(15));
        expect(OfficeLayout().loungeSpots, spots);
        expect(() => spots.add(spots.first), throwsUnsupportedError);

        for (final (index, spot) in spots.indexed) {
          expect(spot.id, index);
        }
        expect(spots.map((s) => s.id).toSet(), hasLength(spots.length));
        expect(spots.map((s) => s.point).toSet(), hasLength(spots.length));

        final coffee = spots
            .where((s) => s.action == OfficeLoungeAction.coffee)
            .toList();
        final movie = spots
            .where((s) => s.action == OfficeLoungeAction.movie)
            .toList();
        final chat = spots
            .where((s) => s.action == OfficeLoungeAction.chat)
            .toList();
        final groupedChat = chat.where((s) => s.group >= 0).toList();
        final spareChat = chat.where((s) => s.group == -1).toList();

        expect(coffee.length, greaterThanOrEqualTo(3));
        expect(movie.length, greaterThanOrEqualTo(6));
        expect(groupedChat.length, greaterThanOrEqualTo(4));
        expect(spareChat.length, greaterThanOrEqualTo(2));
      },
    );

    test(
      'spot nằm trong phòng, tuân thủ footprint và nhóm chat nhìn vào nhau',
      () {
        final loungeRect = layout.zoneRect(OfficeZone.lounge);
        final loungeFurniture = [
          for (final item in layout.furniture)
            if (loungeRect.contains(Offset(item.gx, item.gy))) item,
        ];
        final solid = [
          for (final item in loungeFurniture)
            if (!item.kind.isFloorDecal) item,
        ];
        final movieSeats = [
          for (final item in loungeFurniture)
            if (item.kind == OfficeFurnitureKind.sofa ||
                item.kind == OfficeFurnitureKind.armchair)
              item,
        ];
        final tv = loungeFurniture.singleWhere(
          (i) => i.kind == OfficeFurnitureKind.wallTv,
        );
        final coffeeMachine = loungeFurniture.singleWhere(
          (i) => i.kind == OfficeFurnitureKind.coffeeMachine,
        );

        final chatGroups = <int, List<OfficeLoungeSpot>>{};
        for (final spot in layout.loungeSpots) {
          expect(
            loungeRect.contains(spot.point),
            isTrue,
            reason: 'spot ${spot.id} ngoài phòng giải trí',
          );
          expect(layout.roomOf(spot.point).zone, OfficeZone.lounge);

          switch (spot.action) {
            case OfficeLoungeAction.coffee:
              for (final item in solid) {
                expect(
                  item.footprint.contains(spot.point),
                  isFalse,
                  reason: 'coffee spot ${spot.id} nằm trong ${item.kind.name}',
                );
              }
              expect(spot.lookAt, Offset(coffeeMachine.gx, coffeeMachine.gy));
            case OfficeLoungeAction.movie:
              expect(
                movieSeats.any((seat) => seat.footprint.contains(spot.point)),
                isTrue,
                reason: 'movie spot ${spot.id} không nằm trên sofa/armchair',
              );
              expect(spot.lookAt, Offset(tv.gx, tv.gy));
            case OfficeLoungeAction.chat:
              for (final item in solid) {
                expect(
                  item.footprint.contains(spot.point),
                  isFalse,
                  reason: 'chat spot ${spot.id} nằm trong ${item.kind.name}',
                );
              }
              if (spot.group >= 0) {
                (chatGroups[spot.group] ??= []).add(spot);
              }
          }
        }

        expect(chatGroups.length, greaterThanOrEqualTo(2));
        for (final entry in chatGroups.entries) {
          expect(
            entry.value,
            hasLength(2),
            reason: 'nhóm chat ${entry.key} phải có đúng 2 điểm',
          );
          final a = entry.value[0];
          final b = entry.value[1];
          final distance = (a.point - b.point).distance;
          expect(distance, inInclusiveRange(0.8, 1.2));
          expect(a.lookAt, b.point);
          expect(b.lookAt, a.point);
        }
      },
    );

    test(
      'route từ cửa tới mọi spot và giữa mọi cặp spot hợp lệ và xác định',
      () {
        final door = layout.doorPoint(OfficeZone.lounge);
        final spots = layout.loungeSpots;

        for (final spot in spots) {
          final route = layout.route(door, spot.point);
          expect(route.first, door);
          expect(route.last, spot.point);
          expect(layout.route(door, spot.point), route);
          expect(layout.route(spot.point, door), route.reversed.toList());
          _expectNoWallCrossing(layout, route);
        }

        for (final a in spots) {
          for (final b in spots) {
            final route = layout.route(a.point, b.point);
            expect(route.first, a.point);
            expect(route.last, b.point);
            expect(layout.route(a.point, b.point), route);
            _expectNoWallCrossing(layout, route);
          }
        }
      },
    );
  });
}

/// Mọi đoạn của [route] không được chạm đoạn tường nào (tường đã chừa khe cửa).
void _expectNoWallCrossing(OfficeLayout layout, List<Offset> route) {
  for (var index = 0; index + 1 < route.length; index++) {
    for (final wall in layout.walls) {
      expect(
        _segmentsTouch(route[index], route[index + 1], wall.a, wall.b),
        isFalse,
        reason: 'Route crosses a wall without a door: ${route[index]}',
      );
    }
  }
}

/// Route có đi qua một cửa của phòng thuộc [zone] hay không.
bool _usesDoorOf(OfficeLayout layout, List<Offset> route, OfficeZone zone) {
  final room = layout.rooms.singleWhere((room) => room.zone == zone);
  return layout.doors.any(
    (door) =>
        (door.roomA == room.id || door.roomB == room.id) &&
        route.contains(door.point),
  );
}

const _eps = 1e-9;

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
  return (d1.abs() <= _eps && _inBox(a, c, d)) ||
      (d2.abs() <= _eps && _inBox(b, c, d)) ||
      (d3.abs() <= _eps && _inBox(c, a, b)) ||
      (d4.abs() <= _eps && _inBox(d, a, b));
}
