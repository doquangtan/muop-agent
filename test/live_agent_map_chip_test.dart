import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/agent_map/domain/turn_lanes.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Kiểm tra chip "Agent map · N" trên session THẬT lấy từ server: sub-agent của kế hoạch PM được duyệt
/// phải thuộc đúng lượt đã lập kế hoạch.
///
/// Không chạy mặc định. Cách dùng (sau khi có JSON session từ `GET /api/session?id=`):
///   MUOP_LIVE_SESSION=/duong/dan/session.json flutter test test/live_agent_map_chip_test.dart
void main() {
  final path = Platform.environment['MUOP_LIVE_SESSION'] ?? '';

  test(
    'sub-agent duyệt PM hiện trên lượt đã lập kế hoạch, không hiện trên lượt sau',
    () {
      final json =
          jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
      final session = ConversationSession.fromJson(json);
      final lanes = session.subagentLanes;

      // Nhóm lượt giống `_buildTurnGroups` (canvas/turns.dart): mỗi tin người dùng mở một lượt mới
      final groups = <({AgentStep? user, List<AgentStep> agent})>[];
      AgentStep? currentUser;
      var current = <AgentStep>[];
      var open = false;
      void flush() {
        if (!open) return;
        groups.add((user: currentUser, agent: current));
      }

      for (final step in session.steps) {
        if (step.type == 'USER_INPUT') {
          flush();
          currentUser = step;
          current = <AgentStep>[];
          open = true;
        } else {
          current.add(step);
          open = true;
        }
      }
      flush();

      // Số lane mà chip sẽ hiện cho từng lượt, theo đúng logic của app (có và không có mốc lượt kế tiếp)
      final withFix = <int, int>{};
      final withoutFix = <int, int>{};
      for (var i = 0; i < groups.length; i++) {
        final g = groups[i];
        final nextStart = i + 1 < groups.length
            ? groups[i + 1].user?.createdAt
            : null;
        final key = g.user?.stepIndex ?? -1;
        final span = turnSpan(
          agentSteps: g.agent,
          userStep: g.user,
          nextStart: nextStart,
        );
        withFix[key] = lanesForTurn(lanes, span).length;
        withoutFix[key] = lanesForTurn(
          lanes,
          turnSpan(agentSteps: g.agent, userStep: g.user),
        ).length;
      }

      // ignore: avoid_print
      print('Lượt (user step → số lane chip): sau sửa $withFix, trước sửa $withoutFix');
      // ignore: avoid_print
      print(
        'Lane: ${lanes.length}, các lần gọi spawnedAt: '
        '${lanes.map((l) => l.spawnedAt?.toUtc().toIso8601String()).toList()}',
      );

      final spawnedLanes = lanes.where((l) => l.spawned).length;
      expect(spawnedLanes, greaterThan(0), reason: 'phải có sub-agent được gọi');

      // Lượt đầu (lập kế hoạch) phải có toàn bộ sub-agent của kế hoạch
      final planTurnKey = groups.first.user?.stepIndex ?? -1;
      expect(
        withFix[planTurnKey],
        spawnedLanes,
        reason: 'chip Agent map của lượt lập kế hoạch phải đếm đủ sub-agent',
      );
      // Các lượt sau không nhận lại sub-agent của kế hoạch
      for (final entry in withFix.entries) {
        if (entry.key == planTurnKey) continue;
        expect(entry.value, 0, reason: 'lượt ${entry.key} không được nhận sub-agent của lượt khác');
      }
    },
    skip: path.isEmpty
        ? 'đặt MUOP_LIVE_SESSION=<đường dẫn JSON session> để chạy'
        : false,
  );
}
