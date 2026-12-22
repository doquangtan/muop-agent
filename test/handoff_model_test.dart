import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/bridge/domain/peer_models.dart';

void main() {
  group('providerOfModel', () {
    test('nhận diện provider từ id model cục bộ', () {
      expect(providerOfModel('claude-cli:claude-sonnet-5-5-low'), 'claude-cli');
      expect(providerOfModel('agy:gemini-4-argon-low'), 'agy');
      expect(providerOfModel('haiku'), 'claude-cli');
    });

    test('model máy phụ xét theo id gốc trên máy đó', () {
      expect(
        providerOfModel('peer:claude-cli:claude-opus-5-5-high'),
        'claude-cli',
      );
      expect(providerOfModel('peer:agy:gemini-4-hydrogen-medium'), 'agy');
    });

    test('model Codex có provider riêng, không bị coi là agy', () {
      expect(providerOfModel('codex:gpt-6.3-astra-high'), 'codex');
      expect(providerOfModel('peer:codex:gpt-6.3-astra-high'), 'codex');
    });
  });

  group('needsHandoff', () {
    test('model Codex trong conversation Codex: gửi trực tiếp, không bàn giao', () {
      expect(
        needsHandoff(
          model: 'codex:gpt-6.3-astra-high',
          conversationId: 'cid-codex',
          conversationSource: 'codex',
          isPeerConversation: false,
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
          isPeerConversation: false,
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
          isPeerConversation: false,
        ),
        isTrue,
      );
      expect(
        needsHandoff(
          model: 'agy:gemini-4-argon-low',
          conversationId: 'cid-claude',
          conversationSource: 'claude-cli',
          isPeerConversation: false,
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
          isPeerConversation: false,
        ),
        isFalse,
      );
    });

    test('conversation mới, nguồn chưa biết, hoặc conversation máy phụ: không bàn giao', () {
      expect(
        needsHandoff(
          model: 'agy:gemini-4-argon-low',
          conversationId: '',
          conversationSource: 'claude-cli',
          isPeerConversation: false,
        ),
        isFalse,
      );
      expect(
        needsHandoff(
          model: 'agy:gemini-4-argon-low',
          conversationId: 'cid',
          conversationSource: '',
          isPeerConversation: false,
        ),
        isFalse,
      );
      expect(
        needsHandoff(
          model: 'agy:gemini-4-argon-low',
          conversationId: 'cid',
          conversationSource: 'claude-cli',
          isPeerConversation: true,
        ),
        isFalse,
      );
    });

    test('model máy phụ không bao giờ bàn giao (đi qua cầu nối)', () {
      expect(
        needsHandoff(
          model: 'peer:agy:gemini-4-hydrogen-medium',
          conversationId: 'cid',
          conversationSource: 'claude-cli',
          isPeerConversation: false,
        ),
        isFalse,
      );
    });
  });
}
