import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/interactions/domain/interaction_entities.dart';

/// Trạng thái gửi lại đọc khi mở conversation (`GET /api/chat/retry/state`)
void main() {
  test('đọc đủ lịch đang chờ, quyết định và tin hẹn giờ', () {
    final state = ConversationRetryState.fromJson({
      'ok': true,
      'pending': {
        'conversationId': 'agy-1',
        'provider': 'agy',
        'reason': 'Individual quota reached',
        'retryAt': '2026-12-03T11:57:13+00:00',
        'attempt': 1,
        'maxAttempts': 8,
        'waitSource': 'quota',
        'waitDetail': 'Chờ reset quota',
        'resetAt': '2026-12-03T11:56:13+00:00',
      },
      'decision': null,
      'schedules': [],
    });
    expect(state.pending, isNotNull);
    expect(state.pending!.conversationId, 'agy-1');
    expect(state.pending!.waitSource, 'quota');
    expect(state.decision, isNull);
    expect(state.schedules, isEmpty);
  });

  test('pending và decision đều null thì trạng thái rỗng', () {
    final state = ConversationRetryState.fromJson({
      'ok': true,
      'pending': null,
      'decision': null,
      'schedules': null,
    });
    expect(state.pending, isNull);
    expect(state.decision, isNull);
    expect(state.schedules, isEmpty);
  });

  test('đọc trạng thái đang gửi lại và giữ nguyên khi đổi mốc bắt đầu', () {
    final pending = PendingRetry.fromJson({
      'conversationId': 'agy-2',
      'provider': 'agy',
      'reason': 'quota',
      'retryAt': '2026-12-03T11:57:13+00:00',
      'attempt': 2,
      'maxAttempts': 8,
      'sending': true,
    });
    expect(pending.sending, isTrue);
    final start = DateTime(2026, 11, 29, 12);
    final restarted = pending.withStartedAt(start);
    expect(restarted.sending, isTrue);
    expect(restarted.startedAt, start);
    expect(restarted.key, pending.key);
  });

  test('thiếu trường sending thì mặc định là chưa gửi', () {
    final pending = PendingRetry.fromJson({
      'conversationId': 'agy-3',
      'provider': 'agy',
      'reason': '',
      'retryAt': '2026-12-03T11:57:13+00:00',
      'attempt': 1,
      'maxAttempts': 8,
    });
    expect(pending.sending, isFalse);
  });
}
