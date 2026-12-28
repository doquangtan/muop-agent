import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/chat/domain/handoff_model.dart';

void main() {
  group('providerOfModel', () {
    test('nhận diện provider từ id model cục bộ', () {
      expect(providerOfModel('claude-cli:claude-sonnet-5-5-low'), 'claude-cli');
      expect(providerOfModel('agy:gemini-4-argon-low'), 'agy');
      expect(providerOfModel('haiku'), 'claude-cli');
    });

    test('model Codex có provider riêng, không bị coi là agy', () {
      expect(providerOfModel('codex:gpt-6.3-astra-high'), 'codex');
    });
  });

  group('needsHandoff', () {
    test('model Codex trong conversation Codex: gửi trực tiếp, không bàn giao', () {
      expect(
        needsHandoff(
          model: 'codex:gpt-6.3-astra-high',
          conversationId: 'cid-codex',
          conversationSource: 'codex',
        ),
        isFalse,
      );
    });

    test('model Claude/agy trong conversation Codex: bàn giao', () {
      expect(
        needsHandoff(
          model: 'claude-cli:claude-sonnet-5-5-low',
          conversationId: 'cid-codex',
          conversationSource: 'codex',
        ),
        isTrue,
      );
    });

    test('đổi sang provider khác trong conversation đang có: bàn giao', () {
      expect(
        needsHandoff(
          model: 'claude-cli:claude-sonnet-5-5-low',
          conversationId: 'cid-agy',
          conversationSource: 'agy',
        ),
        isTrue,
      );
      expect(
        needsHandoff(
          model: 'agy:gemini-4-argon-low',
          conversationId: 'cid-claude',
          conversationSource: 'claude-cli',
        ),
        isTrue,
      );
    });

    test('cùng provider: gửi trực tiếp, không bàn giao', () {
      expect(
        needsHandoff(
          model: 'agy:gemini-4-argon-high',
          conversationId: 'cid-agy',
          conversationSource: 'agy',
        ),
        isFalse,
      );
    });

    test('conversation mới hoặc nguồn chưa biết: không bàn giao', () {
      expect(
        needsHandoff(
          model: 'agy:gemini-4-argon-low',
          conversationId: '',
          conversationSource: 'claude-cli',
        ),
        isFalse,
      );
      expect(
        needsHandoff(
          model: 'agy:gemini-4-argon-low',
          conversationId: 'cid',
          conversationSource: '',
        ),
        isFalse,
      );
    });
  });
}
