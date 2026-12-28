import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/office_map/presentation/furniture/office_furniture_kind.dart';

void main() {
  group('OfficeFurnitureKindInfo', () {
    test('có đúng 33 loại nội thất và mọi defaultSize đều dương', () {
      expect(OfficeFurnitureKind.values.length, 33);
      for (final kind in OfficeFurnitureKind.values) {
        final size = kind.defaultSize;
        expect(size.width, greaterThan(0), reason: '$kind width phải > 0');
        expect(size.height, greaterThan(0), reason: '$kind height phải > 0');
      }
      expect(OfficeFurnitureKind.wallTv.defaultSize, const Size(1.6, 0.12));
      expect(
        OfficeFurnitureKind.coffeeMachine.defaultSize,
        const Size(0.7, 0.7),
      );
    });

    test('chỉ rug và entranceMat là floor decal', () {
      final decals = OfficeFurnitureKind.values
          .where((k) => k.isFloorDecal)
          .toSet();
      expect(decals, {
        OfficeFurnitureKind.rug,
        OfficeFurnitureKind.entranceMat,
      });
    });

    test('chỉ whiteboard, wallClock và wallTv là wall mounted', () {
      final wallMounted = OfficeFurnitureKind.values
          .where((k) => k.isWallMounted)
          .toSet();
      expect(wallMounted, {
        OfficeFurnitureKind.whiteboard,
        OfficeFurnitureKind.wallClock,
        OfficeFurnitureKind.wallTv,
      });
    });

    test('seatOffset đúng cho các loại có chỗ ngồi/đứng', () {
      expect(OfficeFurnitureKind.workDesk.seatOffset, const Offset(0, 0.5));
      expect(OfficeFurnitureKind.managerDesk.seatOffset, const Offset(0, 0.6));
      expect(OfficeFurnitureKind.labBench.seatOffset, const Offset(0, 0.55));
      expect(OfficeFurnitureKind.officeChair.seatOffset, Offset.zero);
      expect(OfficeFurnitureKind.sofa.seatOffset, isNull);
      expect(OfficeFurnitureKind.rug.seatOffset, isNull);
    });
  });

  group('OfficeFurniture', () {
    test('footprint hoán đổi width và depth khi quarterTurns lẻ', () {
      const f0 = OfficeFurniture(OfficeFurnitureKind.meetingTable, 4, 6);
      const f1 = OfficeFurniture(
        OfficeFurnitureKind.meetingTable,
        4,
        6,
        quarterTurns: 1,
      );
      const f2 = OfficeFurniture(
        OfficeFurnitureKind.meetingTable,
        4,
        6,
        quarterTurns: 2,
      );
      const f3 = OfficeFurniture(
        OfficeFurnitureKind.meetingTable,
        4,
        6,
        quarterTurns: 3,
      );

      expect(f0.rotatedSize, const Size(5.0, 1.8));
      expect(
        f0.footprint,
        Rect.fromCenter(center: const Offset(4, 6), width: 5.0, height: 1.8),
      );

      expect(f1.rotatedSize, const Size(1.8, 5.0));
      expect(
        f1.footprint,
        Rect.fromCenter(center: const Offset(4, 6), width: 1.8, height: 5.0),
      );

      expect(f2.rotatedSize, const Size(5.0, 1.8));
      expect(f3.rotatedSize, const Size(1.8, 5.0));
    });

    test('seatPoint xoay đúng cho workDesk ở 4 hướng', () {
      const origin0 = OfficeFurniture(OfficeFurnitureKind.workDesk, 0, 0);
      const origin1 = OfficeFurniture(
        OfficeFurnitureKind.workDesk,
        0,
        0,
        quarterTurns: 1,
      );
      const origin2 = OfficeFurniture(
        OfficeFurnitureKind.workDesk,
        0,
        0,
        quarterTurns: 2,
      );
      const origin3 = OfficeFurniture(
        OfficeFurnitureKind.workDesk,
        0,
        0,
        quarterTurns: 3,
      );

      expect(origin0.seatPoint, const Offset(0, 0.5));
      expect(origin1.seatPoint, const Offset(-0.5, 0));
      expect(origin2.seatPoint, const Offset(0, -0.5));
      expect(origin3.seatPoint, const Offset(0.5, 0));

      const shifted = OfficeFurniture(
        OfficeFurnitureKind.workDesk,
        10,
        20,
        quarterTurns: 1,
      );
      expect(shifted.seatPoint, const Offset(9.5, 20));

      const noSeat = OfficeFurniture(OfficeFurnitureKind.bookshelf, 1, 2);
      expect(noSeat.seatPoint, isNull);
    });

    test('ghi đè width và depth có hiệu lực trước khi xoay', () {
      const custom = OfficeFurniture(
        OfficeFurnitureKind.workDesk,
        2,
        3,
        quarterTurns: 1,
        width: 2.4,
        depth: 1.2,
      );
      expect(custom.size, const Size(2.4, 1.2));
      expect(custom.rotatedSize, const Size(1.2, 2.4));
      expect(
        custom.footprint,
        Rect.fromCenter(center: const Offset(2, 3), width: 1.2, height: 2.4),
      );

      const widthOnly = OfficeFurniture(
        OfficeFurnitureKind.workDesk,
        0,
        0,
        width: 3.0,
      );
      expect(widthOnly.size, const Size(3.0, 1.5));
    });

    test('quarterTurns được chuẩn hoá bằng % 4 (5 tương đương 1)', () {
      const f5 = OfficeFurniture(
        OfficeFurnitureKind.workDesk,
        3,
        4,
        quarterTurns: 5,
      );
      const f1 = OfficeFurniture(
        OfficeFurnitureKind.workDesk,
        3,
        4,
        quarterTurns: 1,
      );
      const fNeg3 = OfficeFurniture(
        OfficeFurnitureKind.workDesk,
        3,
        4,
        quarterTurns: -3,
      );

      expect(f5.quarterTurns, 1);
      expect(fNeg3.quarterTurns, 1);
      expect(f5, equals(f1));
      expect(f5.hashCode, equals(f1.hashCode));
      expect(f5.footprint, equals(f1.footprint));
      expect(f5.seatPoint, equals(f1.seatPoint));
    });
  });
}
