import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

Map<String, dynamic> _base({Map<String, dynamic> extra = const {}}) => {
  'id': 'ses_opencode_1',
  'title': 'Hỏi về opencode',
  'createdAt': '2027-01-01T00:00:00Z',
  'updatedAt': '2027-01-01T00:05:00Z',
  'status': 'completed',
  'projectName': 'muop-agent',
  'projectPath': '/home/john/Documents/muop-ecosystem/muop-agent',
  ...extra,
};

void main() {
  group('Session source=opencode', () {
    test('fromJson giữ source opencode và selectedModel kèm biến thể', () {
      final session = ConversationSession.fromJson(
        _base(
          extra: {
            'source': 'opencode',
            'selectedModel': 'opencode:opencode/deepseek-v4.1-flash-free#low',
          },
        ),
      );

      expect(session.source, 'opencode');
      expect(
        session.selectedModel,
        'opencode:opencode/deepseek-v4.1-flash-free#low',
      );
    });

    test('toJson và fromJson giữ nguyên source opencode và provider', () {
      final session = ConversationSession.fromJson(
        _base(
          extra: {
            'source': 'opencode',
            'selectedModel': 'opencode:muse/muse-glimmer-1.5#low',
          },
        ),
      );
      final roundTrip = ConversationSession.fromJson(session.toJson());
      expect(roundTrip.source, 'opencode');
      expect(roundTrip.selectedModel, 'opencode:muse/muse-glimmer-1.5#low');
    });

    test('bước trả lời opencode giữ provider opencode, model và modelEffort', () {
      final step = AgentStep.fromJson({
        'stepIndex': 2,
        'source': 'MODEL',
        'type': 'PLANNER_RESPONSE',
        'status': 'DONE',
        'createdAt': '2027-01-01T00:02:00Z',
        'content': 'Đã xong',
        'provider': 'opencode',
        'model': 'opencode/deepseek-v4.1-flash-free',
        'modelEffort': 'low',
      });

      expect(step.provider, 'opencode');
      expect(step.model, 'opencode/deepseek-v4.1-flash-free');
      expect(step.modelEffort, 'low');
    });

    test('thành viên chuỗi bàn giao có source opencode được đọc đúng', () {
      final member = MergedMemberSummary.fromJson({
        'id': 'ses_opencode_1',
        'label': 'opencode',
        'source': 'opencode',
        'selectedModel': 'opencode:opencode/deepseek-v4.1-flash-free#low',
      });

      expect(member.source, 'opencode');
      expect(
        member.selectedModel,
        'opencode:opencode/deepseek-v4.1-flash-free#low',
      );
    });
  });
}
