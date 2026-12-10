import 'package:flutter_test/flutter_test.dart';

import 'package:muop_agent/features/chat/domain/outgoing_message.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

AgentStep _user(int index, String content) => AgentStep(
  stepIndex: index,
  source: 'USER_EXPLICIT',
  type: 'USER_INPUT',
  status: 'DONE',
  createdAt: DateTime(2026, 12, 2, 10, 0, index),
  content: content,
  thinking: '',
  toolCalls: const [],
  inputTokens: 0,
  outputTokens: 0,
  cacheReadTokens: 0,
  agentName: 'user',
  phase: AgentWorkflowPhase.contractDiscovery,
  vietnameseTitle: 'Người dùng',
  vietnameseDetail: '',
);

OutgoingMessage _msg(
  String text, {
  OutgoingStatus status = OutgoingStatus.sending,
  int baseline = 0,
  DateTime? createdAt,
}) => OutgoingMessage(
  id: newOutgoingId(),
  text: text,
  images: const [],
  targetKey: 'c1',
  projectPath: '/p',
  model: 'agy:x',
  agentName: 'Coordinator',
  baselineCount: baseline,
  createdAt: createdAt ?? DateTime(2026, 12, 2, 10, 0),
  status: status,
);

void main() {
  test('normalizeOutgoingText bỏ khoảng trắng thừa', () {
    expect(normalizeOutgoingText('  a   b\n c  '), 'a b c');
  });

  test('countMatchingUserSteps chỉ đếm bước người dùng khớp nội dung', () {
    final steps = [
      _user(0, 'chào'),
      _user(1, ' chào '),
      _user(2, 'khác'),
      AgentStep(
        stepIndex: 3,
        source: 'MODEL',
        type: 'PLANNER_RESPONSE',
        status: 'DONE',
        createdAt: DateTime(2026, 12, 2),
        content: 'chào',
        thinking: '',
        toolCalls: const [],
        inputTokens: 0,
        outputTokens: 0,
        cacheReadTokens: 0,
        agentName: 'Coordinator',
        phase: AgentWorkflowPhase.contractDiscovery,
        vietnameseTitle: '',
        vietnameseDetail: '',
      ),
    ];
    expect(countMatchingUserSteps('chào', steps), 2);
    expect(countMatchingUserSteps('không có', steps), 0);
  });

  test('tin đang gửi và tin lỗi luôn hiển thị', () {
    final now = DateTime(2026, 12, 2, 10, 1);
    final msgs = [
      _msg('a'),
      _msg('b', status: OutgoingStatus.failed),
    ];
    expect(visibleOutgoing(msgs, const [], now).length, 2);
  });

  test('lượt gửi tới máy phụ: bước người dùng đã làm sạch vẫn khớp tin đang gửi', () {
    // Máy phụ trả bước USER_INPUT đã bỏ khối ngữ cảnh bridge (server làm sạch), nên phải khớp đúng nội dung người dùng gõ
    final now = DateTime(2026, 12, 2, 10, 1);
    final pending = _msg('Đọc notes.txt', status: OutgoingStatus.sent);
    expect(visibleOutgoing([pending], [_user(7, 'Đọc notes.txt')], now), isEmpty);
    expect(visibleOutgoing([pending], [_user(7, 'Đọc khác')], now), [pending]);
  });

  test('tin đã gửi ẩn khi máy chủ đã có bước khớp (không trùng)', () {
    final now = DateTime(2026, 12, 2, 10, 1);
    final sent = _msg('chào', status: OutgoingStatus.sent);
    // Lịch sử chưa có: vẫn hiện
    expect(visibleOutgoing([sent], const [], now), [sent]);
    // Lịch sử có một bước khớp sau lúc gửi (baseline 0): ẩn
    expect(visibleOutgoing([sent], [_user(0, 'chào')], now), isEmpty);
  });

  test('tin trùng nội dung: chỉ ẩn khi số bước khớp vượt mốc lúc gửi', () {
    final now = DateTime(2026, 12, 2, 10, 1);
    // Trước khi gửi đã có một bước "chào" trên máy chủ (baseline 1)
    final sent = _msg('chào', status: OutgoingStatus.sent, baseline: 1);
    expect(visibleOutgoing([sent], [_user(0, 'chào')], now), [sent]);
    expect(
      visibleOutgoing([sent], [_user(0, 'chào'), _user(1, 'chào')], now),
      isEmpty,
    );
  });

  test('tin chỉ có ảnh khớp với câu mặc định của máy chủ', () {
    final now = DateTime(2026, 12, 2, 10, 1);
    final sent = _msg('', status: OutgoingStatus.sent);
    expect(
      visibleOutgoing([sent], [_user(0, kDefaultImagePrompt)], now),
      isEmpty,
    );
  });

  test('tin đã gửi quá hạn giữ thì không hiện nữa', () {
    final sent = _msg(
      'cũ',
      status: OutgoingStatus.sent,
      createdAt: DateTime(2026, 12, 2, 9, 0),
    );
    final now = DateTime(2026, 12, 2, 10, 0);
    expect(visibleOutgoing([sent], const [], now), isEmpty);
  });

  test('mỗi tin có mã riêng', () {
    expect(newOutgoingId(), isNot(newOutgoingId()));
  });
}
