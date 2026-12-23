import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/domain/outgoing_message.dart';
import 'package:muop_agent/features/chat/presentation/outgoing_message_bubble.dart';

ChatImageAttachment _img(String name) => ChatImageAttachment(
  name: name,
  mimeType: 'image/png',
  bytes: Uint8List.fromList([1, 2, 3]),
);

OutgoingMessage _msg(
  OutgoingStatus status, {
  String id = 'm1',
  String text = 'Xin chào',
  String error = '',
  List<ChatImageAttachment> images = const [],
}) => OutgoingMessage(
  id: id,
  text: text,
  images: images,
  targetKey: 'c1',
  projectPath: '/p',
  model: 'agy:x',
  agentName: 'Coordinator',
  createdAt: DateTime(2026, 12, 23, 10),
  status: status,
  error: error,
);

Widget _host(Widget child) => MaterialApp(
  theme: buildAppTheme(
    brightness: Brightness.dark,
    seedColor: const Color(0xFF4C8DFF),
  ),
  home: Scaffold(body: SingleChildScrollView(child: child)),
);

/// Khung thử tối giản mô phỏng đúng luồng tích hợp của ChatView với [OutgoingDispatchState].
class _OutgoingHarness extends StatefulWidget {
  const _OutgoingHarness({required this.controller});
  final _HarnessController controller;

  @override
  State<_OutgoingHarness> createState() => _OutgoingHarnessState();
}

class _HarnessController {
  late void Function(OutgoingMessage) onStart;
  late void Function(ChatSendResult) onResult;
  late void Function(String) onSocketStep;
  late void Function(String) onFlowEvent;
}

class _OutgoingHarnessState extends State<_OutgoingHarness> {
  OutgoingDispatchState _state = const OutgoingDispatchState();

  @override
  void initState() {
    super.initState();
    widget.controller.onStart = (m) =>
        setState(() => _state = startOutgoing(_state, m));
    widget.controller.onResult = (r) =>
        setState(() => _state = settleOutgoingByResult(_state, r));
    widget.controller.onSocketStep = (id) =>
        setState(() => _state = settleOutgoingFromSocket(_state, id));
    widget.controller.onFlowEvent = (roomId) =>
        setState(() => _state = clearSentOutgoingForRoom(_state, roomId));
  }

  @override
  Widget build(BuildContext context) {
    final visible = _state.visibleFor('c1');
    final unconfirmed = _state.unconfirmedFor('c1');
    return Column(
      children: [
        for (final m in visible)
          OutgoingMessageBubble(
            key: ValueKey('outgoing_${m.id}'),
            message: m,
            isMobile: false,
            onRetry: () => setState(() => _state = retryOutgoing(_state, m.id)),
            onCancel: () =>
                setState(() => _state = cancelOutgoing(_state, m.id)),
          ),
        for (final u in unconfirmed)
          OutgoingStatusBanner(
            key: ValueKey('banner_${u.id}'),
            label: u.statusLabel,
            checking: u.status == ChatSendStatus.pending,
            onRecheck: () {},
          ),
      ],
    );
  }
}

void main() {
  testWidgets('đang gửi: hiện Đang gửi, không có nút thử lại / huỷ', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(
        OutgoingMessageBubble(
          message: _msg(OutgoingStatus.sending),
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

  testWidgets(
    'lỗi: hiện lý do, số ảnh đính kèm, Thử lại và Huỷ gọi đúng callback',
    (tester) async {
      var retried = 0;
      var cancelled = 0;
      await tester.pumpWidget(
        _host(
          OutgoingMessageBubble(
            message: _msg(
              OutgoingStatus.failed,
              error: 'bị từ chối',
              images: [_img('a.png'), _img('b.png')],
            ),
            isMobile: false,
            onRetry: () => retried++,
            onCancel: () => cancelled++,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('Chưa gửi được: bị từ chối'), findsOneWidget);
      expect(find.text('2 ảnh đính kèm'), findsOneWidget);
      expect(find.byType(Image), findsNWidgets(2));
      expect(find.text('Đang gửi…'), findsNothing);

      await tester.tap(find.byKey(const Key('outgoing-retry')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('outgoing-cancel')));
      await tester.pump();
      expect(retried, 1);
      expect(cancelled, 1);
    },
  );

  testWidgets(
    'gửi thành công vẫn giữ widget bên phía user, nhận event luồng tin mới thì xóa luôn',
    (tester) async {
      final ctrl = _HarnessController();
      await tester.pumpWidget(_host(_OutgoingHarness(controller: ctrl)));

      ctrl.onStart(_msg(OutgoingStatus.sending, id: 'm-ok', text: 'Tin 1'));
      await tester.pump();
      expect(find.byType(OutgoingMessageBubble), findsOneWidget);
      expect(find.text('Đang gửi…'), findsOneWidget);

      // Server xác nhận accepted -> vẫn giữ tin bên phía user cho tới khi có event luồng tin mới
      ctrl.onResult(
        const ChatSendResult(
          ok: true,
          status: ChatSendStatus.accepted,
          clientMessageId: 'm-ok',
          conversationId: 'c1',
          rootId: 'c1',
          projectPath: '/p',
          delivery: 'steer',
        ),
      );
      await tester.pump();
      expect(find.byType(OutgoingMessageBubble), findsOneWidget);
      expect(find.text('Tin 1'), findsOneWidget);
      expect(find.text('Đã chèn vào lượt đang chạy'), findsOneWidget);
      expect(find.byType(OutgoingStatusBanner), findsNothing);

      // Nhận bất kỳ event nào cập nhật luồng tin mới -> xóa luôn widget
      ctrl.onFlowEvent('c1');
      await tester.pump();
      expect(find.byType(OutgoingMessageBubble), findsNothing);
    },
  );

  testWidgets('lỗi giữ nội dung & ảnh để retry, thành công giữ sent tới khi có event thì xóa', (
    tester,
  ) async {
    final ctrl = _HarnessController();
    await tester.pumpWidget(_host(_OutgoingHarness(controller: ctrl)));

    ctrl.onStart(
      _msg(
        OutgoingStatus.sending,
        id: 'm-retry',
        text: 'Tin có ảnh',
        images: [_img('1.png')],
      ),
    );
    await tester.pump();

    ctrl.onResult(
      const ChatSendResult(
        ok: false,
        status: ChatSendStatus.failed,
        clientMessageId: 'm-retry',
        conversationId: 'c1',
        projectPath: '/p',
        error: 'lỗi trước khi chạy',
      ),
    );
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('Tin có ảnh'), findsOneWidget);
    expect(find.text('1 ảnh đính kèm'), findsOneWidget);
    expect(find.byKey(const Key('outgoing-retry')), findsOneWidget);

    await tester.tap(find.byKey(const Key('outgoing-retry')));
    await tester.pump();
    expect(find.text('Đang gửi…'), findsOneWidget);

    ctrl.onResult(
      const ChatSendResult(
        ok: true,
        status: ChatSendStatus.accepted,
        clientMessageId: 'm-retry',
        conversationId: 'c1',
        rootId: 'c1',
        projectPath: '/p',
      ),
    );
    await tester.pump();
    expect(find.byType(OutgoingMessageBubble), findsOneWidget);
    expect(find.text('Đã gửi'), findsOneWidget);

    ctrl.onFlowEvent('c1');
    await tester.pump();
    expect(find.byType(OutgoingMessageBubble), findsNothing);
  });

  testWidgets('socket đến trước ACK: xóa ngay, ACK trễ không dựng lại widget', (
    tester,
  ) async {
    final ctrl = _HarnessController();
    await tester.pumpWidget(_host(_OutgoingHarness(controller: ctrl)));

    ctrl.onStart(_msg(OutgoingStatus.sending, id: 'm-race', text: 'Race'));
    await tester.pump();
    expect(find.byType(OutgoingMessageBubble), findsOneWidget);

    ctrl.onSocketStep('m-race');
    await tester.pump();
    expect(find.byType(OutgoingMessageBubble), findsNothing);

    ctrl.onResult(
      const ChatSendResult(
        ok: false,
        status: ChatSendStatus.failed,
        clientMessageId: 'm-race',
        conversationId: 'c1',
        projectPath: '/p',
        error: 'ACK trễ',
      ),
    );
    await tester.pump();
    expect(find.byType(OutgoingMessageBubble), findsNothing);
  });

  testWidgets(
    'timeout tách sang OutgoingStatusBanner, không giữ bong bóng chat',
    (tester) async {
      final ctrl = _HarnessController();
      await tester.pumpWidget(_host(_OutgoingHarness(controller: ctrl)));

      ctrl.onStart(_msg(OutgoingStatus.sending, id: 'm-timeout', text: 'Chờ'));
      await tester.pump();
      expect(find.byType(OutgoingMessageBubble), findsOneWidget);

      ctrl.onResult(
        const ChatSendResult(
          ok: false,
          status: ChatSendStatus.unknown,
          clientMessageId: 'm-timeout',
          conversationId: '',
          projectPath: '/p',
          error: 'timeout',
        ),
      );
      await tester.pump();
      expect(find.byType(OutgoingMessageBubble), findsNothing);
      expect(find.byKey(const Key('outgoing-status-banner')), findsOneWidget);
      expect(
        find.textContaining('Chưa xác định được trạng thái gửi'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('outgoing-recheck')), findsOneWidget);
    },
  );

  testWidgets('hai tin cùng nội dung hiển thị và xóa độc lập theo ID', (
    tester,
  ) async {
    final ctrl = _HarnessController();
    await tester.pumpWidget(_host(_OutgoingHarness(controller: ctrl)));

    ctrl.onStart(_msg(OutgoingStatus.sending, id: 'd1', text: 'Trùng'));
    ctrl.onStart(_msg(OutgoingStatus.sending, id: 'd2', text: 'Trùng'));
    await tester.pump();
    expect(find.byType(OutgoingMessageBubble), findsNWidgets(2));

    ctrl.onResult(
      const ChatSendResult(
        ok: true,
        status: ChatSendStatus.accepted,
        clientMessageId: 'd1',
        conversationId: 'c1',
        rootId: 'c1',
        projectPath: '/p',
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    // d1 chuyển sang sent (vẫn hiện), d2 vẫn sending
    expect(find.byType(OutgoingMessageBubble), findsNWidgets(2));
    expect(find.text('Đã gửi'), findsOneWidget);
    expect(find.text('Đang gửi…'), findsOneWidget);

    // Event luồng tin mới chỉ xóa d1 (sent), giữ d2 (sending)
    ctrl.onFlowEvent('c1');
    await tester.pump();
    expect(find.byType(OutgoingMessageBubble), findsOneWidget);
    expect(find.byKey(const ValueKey('outgoing_d1')), findsNothing);
    expect(find.byKey(const ValueKey('outgoing_d2')), findsOneWidget);
  });

  testWidgets('OutgoingStatusBanner khóa nút Kiểm tra lại khi đang checking', (
    tester,
  ) async {
    var tapped = 0;
    await tester.pumpWidget(
      _host(
        OutgoingStatusBanner(
          label: 'Đang kiểm tra trạng thái gửi…',
          checking: true,
          onRecheck: () => tapped++,
        ),
      ),
    );
    await tester.pump();
    final button = tester.widget<TextButton>(
      find.byKey(const Key('outgoing-recheck')),
    );
    expect(button.onPressed, isNull);
    expect(tapped, 0);

    await tester.pumpWidget(
      _host(
        OutgoingStatusBanner(
          label: 'Chưa xác định được trạng thái gửi',
          checking: false,
          onRecheck: () => tapped++,
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('outgoing-recheck')));
    expect(tapped, 1);
  });
}
