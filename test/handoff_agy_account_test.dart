import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/bridge/domain/peer_models.dart';

void main() {
  bool handoff({
    String model = 'agy:gemini-4-argon-medium',
    String source = 'agy',
    String account = '',
    String? target,
  }) => needsHandoff(
    model: model,
    conversationId: 'c1',
    conversationSource: source,
    isPeerConversation: false,
    conversationAgyAccountId: account,
    targetAgyAccountId: target,
  );

  test('cùng agy, chưa chọn tài khoản: không bàn giao', () {
    expect(handoff(), isFalse);
    expect(handoff(account: 'sb-dev'), isFalse);
  });

  test('agy chính sang sandbox và ngược lại: bàn giao', () {
    expect(handoff(target: 'sb-dev'), isTrue);
    expect(handoff(account: 'sb-dev', target: ''), isTrue);
    expect(handoff(account: 'sb-a', target: 'sb-b'), isTrue);
  });

  test('chọn lại đúng tài khoản đang gắn: không bàn giao', () {
    expect(handoff(account: 'sb-dev', target: 'sb-dev'), isFalse);
    expect(handoff(target: ''), isFalse);
  });

  test('khác provider vẫn bàn giao, không phụ thuộc tài khoản', () {
    expect(handoff(source: 'claude-cli', target: 'sb-dev'), isTrue);
    expect(
      handoff(model: 'claude-cli:claude-sonnet-5-5', account: 'sb-dev'),
      isTrue,
    );
  });

  test('hội thoại mới hoặc máy phụ không bàn giao', () {
    expect(
      needsHandoff(
        model: 'agy:x',
        conversationId: '',
        conversationSource: 'agy',
        isPeerConversation: false,
        targetAgyAccountId: 'sb-dev',
      ),
      isFalse,
    );
    expect(
      needsHandoff(
        model: 'agy:x',
        conversationId: 'c1',
        conversationSource: 'agy',
        isPeerConversation: true,
        targetAgyAccountId: 'sb-dev',
      ),
      isFalse,
    );
  });
}
