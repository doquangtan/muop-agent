import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

Map<String, dynamic> _base({Map<String, dynamic> extra = const {}}) => {
      'id': 'codex-rollout-1',
      'title': 'Hỏi về Codex',
      'createdAt': '2026-12-22T01:00:00Z',
      'updatedAt': '2026-12-22T01:05:00Z',
      'status': 'completed',
      'projectName': 'muop-agent',
      'projectPath': '/home/john/Documents/muop-ecosystem/muop-agent',
      ...extra,
    };

void main() {
  group('Session source=codex', () {
    test('fromJson giữ source codex và model kèm mức đã chọn', () {
      final session = ConversationSession.fromJson(_base(extra: {
        'source': 'codex',
        'selectedModel': 'codex:gpt-6-sol-high',
      }));

      expect(session.source, 'codex');
      expect(session.selectedModel, 'codex:gpt-6-sol-high');
    });

    test('thiếu source thì giữ mặc định agy (hành vi cũ không đổi)', () {
      final session = ConversationSession.fromJson(_base());
      expect(session.source, 'agy');
      expect(session.selectedModel, '');
    });

    test('toJson ghi lại source codex để round-trip không mất provider', () {
      final session = ConversationSession.fromJson(_base(extra: {
        'source': 'codex',
      }));
      expect(session.toJson()['source'], 'codex');
      expect(ConversationSession.fromJson(session.toJson()).source, 'codex');
    });

    test('bước trả lời của Codex mang provider codex-cli và model', () {
      final step = AgentStep.fromJson({
        'stepIndex': 3,
        'source': 'MODEL',
        'type': 'PLANNER_RESPONSE',
        'status': 'DONE',
        'createdAt': '2026-12-22T01:02:00Z',
        'content': 'Đã xong',
        'provider': 'codex-cli',
        'model': 'gpt-6-sol-high',
      });

      expect(step.provider, 'codex-cli');
      expect(step.model, 'gpt-6-sol-high');
      expect(step.content, 'Đã xong');
    });

    test('thành viên chuỗi bàn giao có source codex được đọc đúng', () {
      final member = MergedMemberSummary.fromJson({
        'id': 'codex-rollout-1',
        'label': 'Codex',
        'source': 'codex',
        'selectedModel': 'codex:gpt-6-sol-low',
      });

      expect(member.source, 'codex');
      expect(member.selectedModel, 'codex:gpt-6-sol-low');
    });

    test('thành viên không có source vẫn mặc định agy', () {
      final member = MergedMemberSummary.fromJson({'id': 'x'});
      expect(member.source, 'agy');
    });
  });
}
