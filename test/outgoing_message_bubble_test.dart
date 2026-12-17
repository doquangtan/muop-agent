import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/outgoing_message.dart';
import 'package:muop_agent/features/chat/presentation/outgoing_message_bubble.dart';

/// Tin đang gửi: có animation đang gửi, không có nút. Lỗi: có Thử lại / Huỷ và gọi đúng callback.
/// Đã gửi: giữ nguyên bong bóng, không có chữ trạng thái.
void main() {
  OutgoingMessage msg(OutgoingStatus status, {String error = ''}) =>
      OutgoingMessage(
        id: 'm1',
        text: 'Xin chào',
        images: const [],
        targetKey: 'c1',
        projectPath: '/p',
        model: 'agy:x',
        agentName: 'Coordinator',
        baselineCount: 0,
        createdAt: DateTime(2026, 12, 2, 10),
        status: status,
        error: error,
      );

  Widget host(Widget child) => MaterialApp(
    theme: buildAppTheme(
      brightness: Brightness.dark,
      seedColor: const Color(0xFF4C8DFF),
    ),
    home: Scaffold(
      body: SingleChildScrollView(child: child),
    ),
  );

  testWidgets('đang gửi: hiện Đang gửi, không có nút thử lại / huỷ', (
    tester,
  ) async {
    await tester.pumpWidget(
      host(
        OutgoingMessageBubble(
          message: msg(OutgoingStatus.sending),
          isMobile: false,
          onRetry: () {},
          onCancel: () {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Đang gửi…'), findsOneWidget);
    expect(find.byKey(const Key('outgoing-retry')), findsNothing);
    expect(find.byKey(const Key('outgoing-cancel')), findsNothing);
    expect(find.text('Xin chào'), findsOneWidget);
  });

  testWidgets('lỗi: hiện lý do, Thử lại và Huỷ gọi đúng callback', (
    tester,
  ) async {
    var retried = 0;
    var cancelled = 0;
    await tester.pumpWidget(
      host(
        OutgoingMessageBubble(
          message: msg(OutgoingStatus.failed, error: 'mất mạng'),
          isMobile: false,
          onRetry: () => retried++,
          onCancel: () => cancelled++,
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('Chưa gửi được: mất mạng'), findsOneWidget);
    expect(find.text('Đang gửi…'), findsNothing);

    await tester.tap(find.byKey(const Key('outgoing-retry')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('outgoing-cancel')));
    await tester.pump();
    expect(retried, 1);
    expect(cancelled, 1);
  });

  testWidgets('đã gửi: giữ nguyên bong bóng, không có trạng thái hay nút', (
    tester,
  ) async {
    await tester.pumpWidget(
      host(
        OutgoingMessageBubble(
          message: msg(OutgoingStatus.sent),
          isMobile: true,
          onRetry: () {},
          onCancel: () {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Xin chào'), findsOneWidget);
    expect(find.text('Đang gửi…'), findsNothing);
    expect(find.byKey(const Key('outgoing-retry')), findsNothing);
    expect(find.byKey(const Key('outgoing-delivery-label')), findsNothing);
  });

  OutgoingMessage sentWith(String delivery) => OutgoingMessage(
    id: 'm2',
    text: 'Bổ sung',
    images: const [],
    targetKey: 'c1',
    projectPath: '/p',
    model: 'agy:x',
    agentName: 'Coordinator',
    baselineCount: 0,
    createdAt: DateTime(2026, 12, 2, 10),
    status: OutgoingStatus.sent,
    delivery: delivery,
  );

  testWidgets('đã chèn (steer): báo chèn vào lượt đang chạy', (tester) async {
    await tester.pumpWidget(
      host(
        OutgoingMessageBubble(
          message: sentWith('steer'),
          isMobile: false,
          onRetry: () {},
          onCancel: () {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Đã chèn vào lượt đang chạy'), findsOneWidget);
    expect(find.textContaining('xếp hàng'), findsNothing);
  });

  testWidgets('đã xếp hàng (followUp): báo sẽ gửi khi lượt hiện tại xong', (
    tester,
  ) async {
    await tester.pumpWidget(
      host(
        OutgoingMessageBubble(
          message: sentWith('followUp'),
          isMobile: false,
          onRetry: () {},
          onCancel: () {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      find.text('Đã xếp hàng, sẽ gửi khi lượt hiện tại xong'),
      findsOneWidget,
    );
    expect(find.text('Đã chèn vào lượt đang chạy'), findsNothing);
  });
}
