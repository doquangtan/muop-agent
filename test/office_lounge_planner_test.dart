import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/presentation/office_layout.dart';
import 'package:muop_agent/features/office_map/presentation/office_lounge_planner.dart';

void main() {
  final layout = OfficeLayout();
  final spots = layout.loungeSpots;

  group('planLounge', () {
    test('trả về rỗng khi không có cư dân hoặc không có spot', () {
      expect(
        planLounge(residentIds: const [], epoch: 0, spots: spots),
        isEmpty,
      );
      expect(
        planLounge(residentIds: const ['task:a'], epoch: 0, spots: const []),
        isEmpty,
      );
    });

    test('xác định tuyệt đối với cùng đầu vào kể cả khi danh sách spots đảo thứ tự', () {
      final residents = [for (var i = 0; i < 8; i++) 'task:done-$i'];
      final first = planLounge(residentIds: residents, epoch: 7, spots: spots);
      final second = planLounge(
        residentIds: residents,
        epoch: 7,
        spots: spots.reversed.toList(),
      );

      expect(first, equals(second));
    });

    test('mỗi spot tối đa một người và 8 cư dân đều có spot hợp lệ qua nhiều epoch', () {
      final residents = [for (var i = 0; i < 8; i++) 'task:r$i'];
      final validSpotIds = {for (final s in spots) s.id};
      expect(spots.length, greaterThanOrEqualTo(15));

      for (var epoch = 0; epoch < 50; epoch++) {
        final result = planLounge(
          residentIds: residents,
          epoch: epoch,
          spots: spots,
        );
        expect(result.length, 8, reason: 'epoch $epoch phải gán đủ 8 cư dân');

        final usedSpotIds = <int>{};
        for (final id in residents) {
          final assigned = result[id];
          expect(
            assigned,
            isNotNull,
            reason: 'cư dân $id thiếu spot ở epoch $epoch',
          );
          expect(validSpotIds.contains(assigned!.spot.id), isTrue);
          expect(assigned.action, assigned.spot.action);
          expect(
            usedSpotIds.add(assigned.spot.id),
            isTrue,
            reason: 'spot ${assigned.spot.id} bị gán trùng ở epoch $epoch',
          );
        }
      }
    });

    test('8 cư dân đều có spot khi cung cấp đúng 15 spot tối thiểu', () {
      final minimalSpots = <OfficeLoungeSpot>[
        for (var i = 0; i < 3; i++)
          OfficeLoungeSpot(
            id: i,
            action: OfficeLoungeAction.coffee,
            point: Offset(1.0, 10.0 + i * 0.5),
            lookAt: const Offset(0.4, 10.5),
          ),
        for (var i = 0; i < 6; i++)
          OfficeLoungeSpot(
            id: 10 + i,
            action: OfficeLoungeAction.movie,
            point: Offset(3.0 + (i % 3) * 0.7, 11.0 + (i ~/ 3)),
            lookAt: const Offset(4.2, 9.06),
          ),
        const OfficeLoungeSpot(
          id: 20,
          action: OfficeLoungeAction.chat,
          point: Offset(2.55, 14.05),
          lookAt: Offset(3.65, 14.05),
          group: 0,
        ),
        const OfficeLoungeSpot(
          id: 21,
          action: OfficeLoungeAction.chat,
          point: Offset(3.65, 14.05),
          lookAt: Offset(2.55, 14.05),
          group: 0,
        ),
        const OfficeLoungeSpot(
          id: 22,
          action: OfficeLoungeAction.chat,
          point: Offset(4.70, 14.05),
          lookAt: Offset(5.80, 14.05),
          group: 1,
        ),
        const OfficeLoungeSpot(
          id: 23,
          action: OfficeLoungeAction.chat,
          point: Offset(5.80, 14.05),
          lookAt: Offset(4.70, 14.05),
          group: 1,
        ),
        const OfficeLoungeSpot(
          id: 24,
          action: OfficeLoungeAction.chat,
          point: Offset(5.95, 12.15),
          lookAt: Offset(4.20, 12.15),
        ),
        const OfficeLoungeSpot(
          id: 25,
          action: OfficeLoungeAction.chat,
          point: Offset(1.85, 13.30),
          lookAt: Offset(3.10, 14.05),
        ),
      ];
      expect(minimalSpots.length, 15);

      final residents = [for (var i = 0; i < 8; i++) 'task:min-$i'];
      for (var epoch = 0; epoch < 30; epoch++) {
        final result = planLounge(
          residentIds: residents,
          epoch: epoch,
          spots: minimalSpots,
        );
        expect(result.length, 8);
        expect(result.values.map((a) => a.spot.id).toSet().length, 8);
      }
    });

    test('chat luôn theo cặp cùng group trên bố cục phòng giải trí', () {
      for (var count = 1; count <= 8; count++) {
        final residents = [for (var i = 0; i < count; i++) 'task:c$i'];
        for (var epoch = 0; epoch < 40; epoch++) {
          final result = planLounge(
            residentIds: residents,
            epoch: epoch,
            spots: spots,
          );
          final byGroup = <int, List<String>>{};
          for (final entry in result.entries) {
            if (entry.value.action == OfficeLoungeAction.chat) {
              expect(
                entry.value.spot.group,
                greaterThanOrEqualTo(0),
                reason:
                    'cư dân ${entry.key} chat một mình ở epoch $epoch (count=$count)',
              );
              (byGroup[entry.value.spot.group] ??= <String>[]).add(entry.key);
            }
          }
          for (final groupEntry in byGroup.entries) {
            expect(
              groupEntry.value.length,
              2,
              reason:
                  'nhóm chat ${groupEntry.key} ở epoch $epoch phải có đúng 2 người',
            );
          }
        }
      }
    });

    test(
      'rơi về spot chat lẻ group -1 khi cà phê, xem phim và nhóm chat đều kín',
      () {
        final tightSpots = <OfficeLoungeSpot>[
          const OfficeLoungeSpot(
            id: 0,
            action: OfficeLoungeAction.coffee,
            point: Offset(1.2, 10.2),
            lookAt: Offset(0.4, 10.35),
          ),
          const OfficeLoungeSpot(
            id: 1,
            action: OfficeLoungeAction.movie,
            point: Offset(4.2, 11.15),
            lookAt: Offset(4.2, 9.06),
          ),
          const OfficeLoungeSpot(
            id: 2,
            action: OfficeLoungeAction.chat,
            point: Offset(2.55, 14.05),
            lookAt: Offset(3.65, 14.05),
            group: 0,
          ),
          const OfficeLoungeSpot(
            id: 3,
            action: OfficeLoungeAction.chat,
            point: Offset(3.65, 14.05),
            lookAt: Offset(2.55, 14.05),
            group: 0,
          ),
          const OfficeLoungeSpot(
            id: 4,
            action: OfficeLoungeAction.chat,
            point: Offset(5.95, 12.15),
            lookAt: Offset(4.20, 12.15),
          ),
        ];
        final residents = [for (var i = 0; i < 5; i++) 'task:tight-$i'];
        final result = planLounge(
          residentIds: residents,
          epoch: 0,
          spots: tightSpots,
        );
        expect(result.length, 5);
        expect(result.values.map((a) => a.spot.id).toSet().length, 5);
        expect(
          result.values.any((a) => a.spot.id == 4 && a.spot.group == -1),
          isTrue,
        );
      },
    );

    test('epoch khác nhau cho kết quả khác ở ít nhất vài người và đủ cả ba hành động', () {
      final residents = [for (var i = 0; i < 8; i++) 'task:npc-$i'];
      final epoch0 = planLounge(residentIds: residents, epoch: 0, spots: spots);
      final epoch1 = planLounge(residentIds: residents, epoch: 1, spots: spots);

      final changedCount = residents
          .where((id) => epoch0[id] != epoch1[id])
          .length;
      expect(changedCount, greaterThanOrEqualTo(2));

      final seenActions = <OfficeLoungeAction>{};
      for (var epoch = 0; epoch < 20; epoch++) {
        final plan = planLounge(
          residentIds: residents,
          epoch: epoch,
          spots: spots,
        );
        for (final assignment in plan.values) {
          seenActions.add(assignment.action);
        }
      }
      expect(seenActions, equals(OfficeLoungeAction.values.toSet()));
    });

    test('loungeStaggerDelayMs xác định và nằm trong 0..3000 ms', () {
      final delays = <int>{};
      for (var i = 0; i < 8; i++) {
        final d1 = loungeStaggerDelayMs('task:npc-$i', 3);
        final d2 = loungeStaggerDelayMs('task:npc-$i', 3);
        expect(d1, equals(d2));
        expect(d1, inInclusiveRange(0, 3000));
        delays.add(d1);
      }
      expect(delays.length, greaterThan(1));
    });
  });
}
