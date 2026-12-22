import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/presentation/plan_permission_card.dart';
import 'package:muop_agent/features/interactions/presentation/interaction_dialogs.dart';

/// Thẻ duyệt kế hoạch của Claude (`ExitPlanMode`): mở hộp thoại, khóa khi đang gửi, hiện lỗi từ máy chủ.
void main() {
  PermissionRequest planRequest({String plan = '# Kế hoạch\n\n- Bước 1\n- Bước 2'}) =>
      PermissionRequest(
        requestId: 'plan-1',
        toolName: 'ExitPlanMode',
        input: {'plan': plan},
        createdAt: DateTime(2026, 12, 22, 9),
      );

  Future<void> pump(
    WidgetTester tester, {
    required PermissionRequest r,
    required Future<String?> Function(PlanDecision, String) onDecision,
  }) async {
    tester.view.physicalSize = const Size(800, 900);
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
            child: PlanPermissionCard(request: r, onDecision: onDecision),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  test('PermissionRequest nhận biết ExitPlanMode và đọc nội dung kế hoạch', () {
    final r = planRequest();
    expect(r.isPlan, isTrue);
    expect(r.planMarkdown, contains('Bước 1'));
    final bash = PermissionRequest(
      requestId: 'b1',
      toolName: 'Bash',
      input: {'command': 'ls'},
      createdAt: DateTime(2026, 12, 22),
    );
    expect(bash.isPlan, isFalse);
    expect(bash.planMarkdown, '');
  });

  testWidgets('hiện tiêu đề và đoạn đầu kế hoạch', (tester) async {
    await pump(
      tester,
      r: planRequest(),
      onDecision: (_, _) async => null,
    );
    expect(find.byKey(const Key('plan-permission-card')), findsOneWidget);
    expect(
      find.text('Agent đã trình kế hoạch, chờ bạn duyệt'),
      findsOneWidget,
    );
    expect(find.textContaining('Bước 1'), findsOneWidget);
  });

  testWidgets('duyệt trong hộp thoại gửi quyết định approve', (tester) async {
    PlanDecision? sent;
    await pump(
      tester,
      r: planRequest(),
      onDecision: (decision, feedback) async {
        sent = decision;
        return null;
      },
    );
    await tester.tap(find.byKey(const Key('plan-permission-review')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Duyệt kế hoạch'));
    await tester.pumpAndSettle();
    expect(sent, PlanDecision.approve);
  });

  testWidgets('khóa nút khi đang gửi và hiện lỗi khi máy chủ từ chối', (
    tester,
  ) async {
    final completer = Completer<String?>();
    await pump(
      tester,
      r: planRequest(),
      onDecision: (_, _) => completer.future,
    );
    await tester.tap(find.byKey(const Key('plan-permission-review')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Duyệt kế hoạch'));
    await tester.pump();

    // Đang gửi: nhãn trạng thái hiện ngay và nút xem bị khóa
    expect(find.byKey(const Key('plan-permission-busy')), findsOneWidget);
    final reviewButton = tester.widget<FilledButton>(
      find.byKey(const Key('plan-permission-review')),
    );
    expect(reviewButton.onPressed, isNull);

    completer.complete('Kế hoạch đã thay đổi trên máy chủ');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('plan-permission-busy')), findsNothing);
    expect(
      find.byKey(const Key('plan-permission-error')),
      findsOneWidget,
    );
    // Lỗi hiện cả trong hộp thoại đang mở và trong thẻ
    expect(find.text('Kế hoạch đã thay đổi trên máy chủ'), findsWidgets);
    final reopened = tester.widget<FilledButton>(
      find.byKey(const Key('plan-permission-review')),
    );
    expect(reopened.onPressed, isNotNull);
  });
  testWidgets('hủy plan gửi PlanDecision.cancel không kèm góp ý', (tester) async {
    PlanDecision? sent;
    String? sentFeedback;
    await pump(
      tester,
      r: planRequest(),
      onDecision: (decision, feedback) async {
        sent = decision;
        sentFeedback = feedback;
        return null;
      },
    );
    await tester.tap(find.byKey(const Key('plan-permission-review')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hủy plan'));
    await tester.pumpAndSettle();
    expect(sent, PlanDecision.cancel);
    expect(sentFeedback, '');
  });

  testWidgets('góp ý: nút gửi bị khóa tới khi có chữ, rồi gửi đúng nội dung đã cắt khoảng trắng',
      (tester) async {
    PlanDecision? sent;
    String? sentFeedback;
    await pump(
      tester,
      r: planRequest(),
      onDecision: (decision, feedback) async {
        sent = decision;
        sentFeedback = feedback;
        return null;
      },
    );
    await tester.tap(find.byKey(const Key('plan-permission-review')));
    await tester.pumpAndSettle();

    OutlinedButton feedbackButton() => tester.widget<OutlinedButton>(
          find.widgetWithText(OutlinedButton, 'Gửi góp ý'),
        );
    expect(feedbackButton().onPressed, isNull, reason: 'chưa có góp ý thì không gửi được');

    await tester.enterText(find.byType(TextField), '   Thêm bước kiểm thử  ');
    await tester.pump();
    expect(feedbackButton().onPressed, isNotNull);

    await tester.tap(find.text('Gửi góp ý'));
    await tester.pumpAndSettle();
    expect(sent, PlanDecision.feedback);
    expect(sentFeedback, 'Thêm bước kiểm thử');
  });

  testWidgets('kế hoạch rỗng vẫn hiện thẻ và mở được hộp thoại', (tester) async {
    await pump(
      tester,
      r: planRequest(plan: '   \n  '),
      onDecision: (_, _) async => null,
    );
    expect(find.byKey(const Key('plan-permission-card')), findsOneWidget);
    expect(find.byKey(const Key('plan-permission-preview')), findsNothing);
    await tester.tap(find.byKey(const Key('plan-permission-review')));
    await tester.pumpAndSettle();
    expect(find.text('Không có nội dung chi tiết.'), findsOneWidget);
  });
}
