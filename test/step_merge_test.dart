import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/sessions/domain/step_merge.dart';

/// Bước giả lập với thời điểm tạo tùy chỉnh. `stepIndex` có thể trùng (agy ghi như vậy khi lượt có ảnh chuyển
/// từ ACP sang hub, xem AGENTS.md mục 8.15).
AgentStep _step(
  int index,
  String type,
  DateTime at, {
  String content = '',
  String status = 'DONE',
}) {
  return AgentStep(
    stepIndex: index,
    source: type == 'USER_INPUT' ? 'USER_EXPLICIT' : 'MODEL',
    type: type,
    status: status,
    createdAt: at,
    content: content,
    thinking: '',
    toolCalls: const [],
    inputTokens: 0,
    outputTokens: 0,
    cacheReadTokens: 0,
    agentName: 'Coordinator',
    phase: AgentWorkflowPhase.contractDiscovery,
    vietnameseTitle: 'Trả lời',
    vietnameseDetail: '',
  );
}

List<String> _contents(List<AgentStep> steps) =>
    steps.map((s) => s.content).toList();

void main() {
  // Lượt có ảnh (ACP) ghi bước 154..165, sau đó lượt hub ghi lại bắt đầu từ chỉ số 156.
  final t0 = DateTime.utc(2026, 12, 16, 16, 32, 19);
  final acpTurn = [
    _step(154, 'USER_INPUT', t0, content: 'không hoạt động'),
    _step(155, 'SYSTEM_MESSAGE', t0, content: 'sys'),
    _step(156, 'PLANNER_RESPONSE', t0, content: 'đáp acp'),
    _step(157, 'GENERIC', t0.add(const Duration(seconds: 4)), content: 'tool'),
    _step(165, 'PLANNER_RESPONSE', t0.add(const Duration(seconds: 25)),
        content: 'kết thúc acp'),
  ];
  final userLater = DateTime.utc(2026, 12, 16, 16, 33, 33);
  final hubUser = _step(156, 'USER_INPUT', userLater,
      content: 'khi nào chạy alone');
  final hubSystem = _step(157, 'SYSTEM_MESSAGE', userLater,
      content: 'sys hub');
  final hubPlanner = _step(158, 'PLANNER_RESPONSE', userLater,
      content: 'đáp hub');

  group('stepKey', () {
    test('cùng chỉ số nhưng khác loại hoặc thời điểm thì khác khóa', () {
      expect(stepKey(acpTurn[2]) == stepKey(hubUser), isFalse);
      expect(stepKey(acpTurn[3]) == stepKey(hubSystem), isFalse);
    });

    test('nội dung đổi không đổi khóa (bước đang chạy cập nhật tại chỗ)', () {
      final running = _step(157, 'GENERIC', t0, content: 'a', status: 'RUNNING');
      final done = _step(157, 'GENERIC', t0, content: 'b');
      expect(stepKey(running), stepKey(done));
    });
  });

  group('mergeNewerSteps', () {
    test('bước trùng chỉ số không bị loại: tin người dùng và phản hồi mới được nối vào', () {
      final merged = mergeNewerSteps(acpTurn, [hubUser, hubSystem, hubPlanner]);
      expect(_contents(merged), [
        'không hoạt động',
        'sys',
        'đáp acp',
        'tool',
        'kết thúc acp',
        'khi nào chạy alone',
        'sys hub',
        'đáp hub',
      ]);
    });

    test('không sắp lại theo stepIndex: thứ tự xuất hiện được giữ', () {
      final merged = mergeNewerSteps(acpTurn, [hubUser]);
      expect(merged.last.content, 'khi nào chạy alone');
      expect(merged.map((s) => s.stepIndex).toList(), [
        154, 155, 156, 157, 165, 156,
      ]);
    });

    test('snapshot trùng bước cũ thì cập nhật bước cuối tại chỗ, không nhân đôi', () {
      final existing = [acpTurn[0], acpTurn[1]];
      final updated = _step(155, 'SYSTEM_MESSAGE', t0, content: 'sys mới');
      final merged = mergeNewerSteps(existing, [acpTurn[0], updated]);
      expect(_contents(merged), ['không hoạt động', 'sys mới']);
    });

    test('bước cũ của thành viên chuỗi đến sau snapshot được chèn đúng thời gian, không nối cuối', () {
      // Client đang có lịch sử Claude gốc: 18/12 07:44 → 19/12 06:52 (mới nhất)
      final claudeOld = _step(45, 'PLANNER_RESPONSE',
          DateTime.utc(2026, 12, 18, 7, 44, 2), content: 'claude sáng');
      final claudeLatest = _step(2141, 'PLANNER_RESPONSE',
          DateTime.utc(2026, 12, 19, 6, 52, 3), content: 'claude mới nhất');
      // Snapshot mang thêm bước agy ghi lúc 18/12 19:14 (cũ hơn bước mới nhất nhiều giờ)
      final agyOld = _step(3, 'PLANNER_RESPONSE',
          DateTime.utc(2026, 12, 18, 19, 14, 46), content: 'agy 19:14');
      final merged = mergeNewerSteps([claudeOld, claudeLatest], [agyOld]);
      expect(_contents(merged), ['claude sáng', 'agy 19:14', 'claude mới nhất']);
    });

    test('bước mới hơn mọi bước hiện có vẫn nối cuối (hành vi cũ không đổi)', () {
      final merged = mergeNewerSteps(acpTurn, [hubPlanner]);
      expect(merged.last.content, 'đáp hub');
    });

    test('incoming rỗng hoặc existing rỗng', () {
      expect(mergeNewerSteps(acpTurn, const []), same(acpTurn));
      expect(mergeNewerSteps(const [], acpTurn), acpTurn);
    });
  });

  group('prependOlderSteps', () {
    test('trang cũ chỉ chèn bước chưa có, giữ thứ tự trang', () {
      final existing = [hubUser, hubSystem];
      final page = [acpTurn[3], acpTurn[4], hubUser];
      final merged = prependOlderSteps(existing, page);
      expect(_contents(merged), ['tool', 'kết thúc acp', 'khi nào chạy alone', 'sys hub']);
    });

    test('trang không có bước mới trả về đúng danh sách cũ', () {
      final existing = [hubUser];
      expect(prependOlderSteps(existing, [hubUser]), same(existing));
    });
  });

  group('preserveOlderSteps', () {
    test('snapshot chỉ có các bước cuối: giữ bước cũ đã phân trang', () {
      final existing = [...acpTurn, hubUser];
      final snapshot = [acpTurn[4], hubUser];
      final merged = preserveOlderSteps(existing, snapshot);
      expect(merged.length, existing.length);
      expect(_contents(merged).first, 'không hoạt động');
    });

    test('snapshot đầy đủ hơn thì dùng snapshot', () {
      final existing = [acpTurn[0]];
      final snapshot = [acpTurn[0], acpTurn[1], hubUser];
      expect(preserveOlderSteps(existing, snapshot), same(snapshot));
    });
  });
}
