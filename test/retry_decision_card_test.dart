import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/interactions/domain/interaction_entities.dart';
import 'package:muop_agent/features/interactions/presentation/retry_decision_card.dart';

/// Thẻ quyết định gửi lại nằm trong khung chat (không phải hộp thoại).
void main() {
  RetryDecision decision({int attempt = 1, int maxAttempts = 8}) =>
      RetryDecision(
        conversationId: 'conv-agy-1',
        provider: 'agy',
        reason: 'MODEL_CAPACITY_EXHAUSTED',
        attempt: attempt,
        maxAttempts: maxAttempts,
        createdAt: DateTime(2026, 11, 29, 11),
      );

  Future<void> pumpCard(
    WidgetTester tester, {
    required RetryDecision d,
    required List<Object> calls,
    Size size = const Size(800, 600),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(10),
            child: RetryDecisionCard(
              decision: d,
              onConfirm: (auto) async => calls.add(('confirm', auto)),
              onDismiss: () async => calls.add('dismiss'),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('hiện trong khung, không mở hộp thoại, checkbox mặc định tắt', (
    tester,
  ) async {
    final calls = <Object>[];
    await pumpCard(tester, d: decision(), calls: calls);
    expect(find.byKey(const Key('retry-decision-card')), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('agy đang báo hết quota'), findsOneWidget);
    expect(find.textContaining('lần thử 1/8'), findsOneWidget);
    expect(find.text('MODEL_CAPACITY_EXHAUSTED'), findsOneWidget);
    final box = tester.widget<CheckboxListTile>(
      find.byKey(const Key('retry-decision-auto')),
    );
    expect(box.value, isFalse);
  });

  testWidgets('hẹn gửi lại không tick thì autoRetry là false', (tester) async {
    final calls = <Object>[];
    await pumpCard(tester, d: decision(), calls: calls);
    await tester.tap(find.byKey(const Key('retry-decision-confirm')));
    await tester.pumpAndSettle();
    expect(calls, [('confirm', false)]);
  });

  testWidgets('tick "lần sau tự động" rồi hẹn gửi lại thì autoRetry là true', (
    tester,
  ) async {
    final calls = <Object>[];
    await pumpCard(tester, d: decision(), calls: calls);
    await tester.tap(find.byKey(const Key('retry-decision-auto')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('retry-decision-confirm')));
    await tester.pumpAndSettle();
    expect(calls, [('confirm', true)]);
  });

  testWidgets('bỏ qua gọi onDismiss', (tester) async {
    final calls = <Object>[];
    await pumpCard(tester, d: decision(), calls: calls);
    await tester.tap(find.byKey(const Key('retry-decision-skip')));
    await tester.pumpAndSettle();
    expect(calls, ['dismiss']);
  });

  testWidgets('hết số lần tự gửi lại: nói rõ đã thử đủ và hỏi hẹn thêm', (
    tester,
  ) async {
    final calls = <Object>[];
    await pumpCard(
      tester,
      d: decision(attempt: 2, maxAttempts: 1),
      calls: calls,
    );
    expect(find.textContaining('Đã tự thử 1/1 lần'), findsOneWidget);
    expect(find.textContaining('vẫn báo giới hạn sau 1 lần'), findsOneWidget);
    expect(find.text('Hẹn gửi lại'), findsOneWidget);
  });

  testWidgets('khung điện thoại 320px không tràn', (tester) async {
    final calls = <Object>[];
    await pumpCard(
      tester,
      d: decision(),
      calls: calls,
      size: const Size(320, 640),
    );
    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('retry-decision-confirm')), findsOneWidget);
  });

  group('RetryDecision', () {
    test('đọc từ JSON của server và tạo khóa theo lần thử', () {
      final d = RetryDecision.fromJson({
        'conversationId': 'conv-9',
        'provider': 'claude-cli',
        'reason': 'Usage limit reached',
        'attempt': 2,
        'maxAttempts': 8,
        'createdAt': '2026-11-29T04:00:00Z',
      });
      expect(d.conversationId, 'conv-9');
      expect(d.attempt, 2);
      expect(d.key, 'conv-9#2');
      expect(retryProviderLabel(d.provider), 'Claude');
    });

    test('provider agy hiển thị là agy', () {
      expect(retryProviderLabel('agy'), 'agy');
    });
  });
}
