import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

ConversationSession _session(String id, {bool pinned = false}) {
  return ConversationSession(
    id: id,
    title: 'Conversation $id',
    createdAt: DateTime.utc(2026, 12, 17),
    updatedAt: DateTime.utc(2026, 12, 17),
    status: AgentStatus.completed,
    currentPhase: AgentWorkflowPhase.values.first,
    steps: const [],
    subagentLanes: const [],
    filesTouched: const [],
    commandsRun: const [],
    totalInputTokens: 0,
    totalOutputTokens: 0,
    totalCacheTokens: 0,
    projectName: 'muop-agent',
    projectPath: '/tmp/muop-agent',
    pinned: pinned,
  );
}

void main() {
  group('Ghim conversation (trạng thái từ máy chủ)', () {
    test('fromJson đọc pinned từ sessions:list, mặc định false khi thiếu', () {
      final base = {
        'id': 'c1',
        'title': 'T',
        'createdAt': '2026-12-17T00:00:00Z',
        'updatedAt': '2026-12-17T00:00:00Z',
        'status': 'completed',
        'projectName': 'p',
        'projectPath': '/p',
      };
      expect(ConversationSession.fromJson({...base, 'pinned': true}).pinned,
          isTrue);
      expect(ConversationSession.fromJson({...base, 'pinned': false}).pinned,
          isFalse);
      expect(ConversationSession.fromJson(base).pinned, isFalse);
    });

    test('copyWith và toJson giữ cờ pinned', () {
      final s = _session('c1');
      expect(s.copyWith(pinned: true).pinned, isTrue);
      expect(s.copyWith().pinned, isFalse);
      expect(_session('c2', pinned: true).toJson()['pinned'], isTrue);
    });

    test('pinnedFirst đưa conversation đã ghim lên đầu, giữ thứ tự cũ', () {
      final list = [
        _session('a'),
        _session('b', pinned: true),
        _session('c'),
        _session('d', pinned: true),
        _session('e'),
      ];
      final ordered = pinnedFirst(list).map((s) => s.id).toList();
      expect(ordered, ['b', 'd', 'a', 'c', 'e']);
    });

    test('pinnedFirst với danh sách rỗng hoặc chưa ghim giữ nguyên', () {
      expect(pinnedFirst(const []), isEmpty);
      final list = [_session('x'), _session('y')];
      expect(pinnedFirst(list).map((s) => s.id).toList(), ['x', 'y']);
    });
  });
}
