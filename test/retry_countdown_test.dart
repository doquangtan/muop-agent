import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/interactions/domain/interaction_entities.dart';
import 'package:muop_agent/features/interactions/presentation/rate_retry_widgets.dart';
import 'package:muop_agent/features/interactions/presentation/retry_config_sheet.dart';
import 'package:muop_agent/features/interactions/presentation/schedule_send_sheet.dart';

Widget _app(Widget child) => MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF4C8DFF),
        brightness: Brightness.dark,
      ),
      home: Scaffold(body: Center(child: child)),
    );

PendingRetry _retry({required DateTime retryAt, DateTime? startedAt}) =>
    PendingRetry(
      conversationId: 'c1',
      provider: 'claude-cli',
      reason: 'Usage limit reached',
      retryAt: retryAt,
      attempt: 2,
      maxAttempts: 8,
      waitDetail: 'Chờ 5 phút (theo cấu hình)',
      startedAt: startedAt,
    );

/// Chạy đủ khung để animation của bottom sheet kết thúc (đồng hồ đếm ngược vẫn đang chạy)
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  group('retryRemainingFraction', () {
    final start = DateTime(2026, 11, 29, 10);
    final retryAt = start.add(const Duration(minutes: 10));

    test('vừa bắt đầu thì bằng 1, đến giờ thì bằng 0', () {
      expect(
        retryRemainingFraction(start: start, retryAt: retryAt, now: start),
        1,
      );
      expect(
        retryRemainingFraction(start: start, retryAt: retryAt, now: retryAt),
        0,
      );
    });

    test('nửa đường thì bằng 0.5 và được kẹp trong [0, 1]', () {
      expect(
        retryRemainingFraction(
          start: start,
          retryAt: retryAt,
          now: start.add(const Duration(minutes: 5)),
        ),
        closeTo(0.5, 1e-9),
      );
      expect(
        retryRemainingFraction(
          start: start,
          retryAt: retryAt,
          now: start.add(const Duration(minutes: 20)),
        ),
        0,
      );
      expect(
        retryRemainingFraction(
          start: start,
          retryAt: retryAt,
          now: start.subtract(const Duration(minutes: 1)),
        ),
        1,
      );
    });

    test('khoảng chờ không dương thì bằng 0, không chia cho 0', () {
      expect(
        retryRemainingFraction(start: retryAt, retryAt: retryAt, now: start),
        0,
      );
    });
  });

  group('ScheduledSend', () {
    test('đọc từ JSON của server', () {
      final item = ScheduledSend.fromJson({
        'id': 'sched-1',
        'conversationId': 'c9',
        'projectPath': '/p',
        'model': 'claude-cli:claude-haiku-5-5',
        'agentName': '',
        'prompt': 'làm tiếp',
        'runAt': '2026-11-29T10:05:00Z',
        'createdAt': '2026-11-29T10:00:00Z',
      });
      expect(item.id, 'sched-1');
      expect(item.conversationId, 'c9');
      expect(item.prompt, 'làm tiếp');
      expect(item.runAt, DateTime.parse('2026-11-29T10:05:00Z'));
    });
  });

  group('formatScheduleTime', () {
    test('cùng ngày chỉ hiện giờ, khác ngày thêm dd/MM', () {
      final now = DateTime(2026, 11, 29, 9);
      expect(
        formatScheduleTime(DateTime(2026, 11, 29, 14, 30, 5), now: now),
        '14:30:05',
      );
      expect(
        formatScheduleTime(DateTime(2026, 11, 30, 8, 0, 0), now: now),
        '30/11 08:00:00',
      );
    });
  });

  group('kiểm tra thời gian hẹn', () {
    int? check(String h, String m, String s, List<String?> errors) {
      return scheduleTotalSeconds(
        hours: h,
        minutes: m,
        seconds: s,
        reportError: errors.add,
      );
    }

    test('ghép giờ, phút, giây thành số giây', () {
      final errors = <String?>[];
      expect(check('1', '2', '3', errors), 3723);
      expect(check('', '', '', errors), 0);
      expect(errors.last, isNull);
    });

    test('phút, giây quá 59 và quá 7 ngày bị từ chối', () {
      final errors = <String?>[];
      expect(check('0', '60', '0', errors), isNull);
      expect(errors.last, 'Phút và giây phải từ 0 đến 59');
      expect(check('169', '0', '0', errors), isNull);
      expect(errors.last, 'Hẹn tối đa 7 ngày');
      expect(check('168', '0', '0', errors), 168 * 3600);
    });

    test('splitScheduleSeconds ngược với cách ghép', () {
      expect(splitScheduleSeconds(3723), (1, 2, 3));
    });
  });

  testWidgets('bảng hẹn giờ: chip nhanh đặt thời gian, xác nhận trả về số giây',
      (tester) async {
    int? result;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () async {
                  result = await showScheduleSendSheet(context: context);
                },
                child: const Text('mở'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('mở'));
    await _settle(tester);

    await tester.tap(find.text('30 phút'));
    await tester.pump();
    expect(
      find.widgetWithText(TextField, '30'),
      findsOneWidget,
      reason: 'ô phút phải hiện 30',
    );
    expect(find.text('Hẹn giờ gửi'), findsWidgets);

    await tester.tap(find.widgetWithText(FilledButton, 'Hẹn giờ gửi'));
    await _settle(tester);
    expect(result, 1800);
  });

  testWidgets('bảng hẹn giờ: 0 giây thì nút là Gửi ngay', (tester) async {
    tester.view.physicalSize = const Size(900, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    int? result;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () async {
                  result = await showScheduleSendSheet(
                    context: context,
                    initialSeconds: 0,
                  );
                },
                child: const Text('mở'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('mở'));
    await _settle(tester);

    expect(find.text('Gửi ngay'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Gửi ngay'));
    await _settle(tester);
    expect(result, 0);
  });

  testWidgets('dải đếm ngược hiện tiêu đề, đếm theo giây và gọi hủy',
      (tester) async {
    var clock = DateTime(2026, 11, 29, 10);
    var cancelled = 0;
    await tester.pumpWidget(
      _app(
        PendingSendStrip(
          icon: Icons.schedule_send_rounded,
          title: 'Hẹn gửi lúc 10:02:05',
          subtitle: 'làm tiếp',
          retryAt: clock.add(const Duration(seconds: 125)),
          accent: const Color(0xFF4C8DFF),
          onCancel: () async => cancelled++,
        ),
      ),
    );
    expect(find.text('Hẹn gửi lúc 10:02:05'), findsOneWidget);
    // Không có callback gửi ngay thì không có nút
    expect(find.text('Gửi ngay'), findsNothing);

    await tester.tap(find.text('Hủy'));
    await tester.pump();
    expect(cancelled, 1);
    await _settle(tester);
  });

  testWidgets('dải lịch gửi lại có nút gửi ngay và báo lỗi khi thất bại',
      (tester) async {
    var sent = 0;
    await tester.pumpWidget(
      _app(
        PendingSendStrip(
          icon: Icons.hourglass_top_rounded,
          title: 'Đã chạm giới hạn',
          subtitle: 'lần 2/8',
          retryAt: DateTime.now().add(const Duration(minutes: 3)),
          accent: const Color(0xFFFFB300),
          onCancel: () async {},
          onSendNow: () async {
            sent++;
            return (ok: false, message: 'Không có lịch tự gửi lại đang chờ');
          },
        ),
      ),
    );
    await tester.tap(find.text('Gửi ngay'));
    await _settle(tester);
    expect(sent, 1);
    expect(find.text('Không có lịch tự gửi lại đang chờ'), findsOneWidget);
    expect(find.text('Gửi ngay'), findsOneWidget);
  });

  testWidgets('đếm ngược theo giây và đổi sang Đang gửi lại khi đến giờ',
      (tester) async {
    var clock = DateTime(2026, 11, 29, 10);
    final retry = _retry(retryAt: clock.add(const Duration(seconds: 125)));
    await tester.pumpWidget(
      _app(
        RetryCountdown(
          retryAt: retry.retryAt,
          textStyle: const TextStyle(),
          clock: () => clock,
        ),
      ),
    );
    expect(find.text('02:05'), findsOneWidget);

    // Ticker 1 giây một nhịp khi không có vòng: sau 1 giây còn 02:04
    clock = clock.add(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('02:04'), findsOneWidget);

    clock = clock.add(const Duration(seconds: 200));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Đang gửi lại…'), findsOneWidget);
  });

  testWidgets('vòng tiến độ vẽ theo thời gian còn lại và tắt khi rời cây',
      (tester) async {
    var clock = DateTime(2026, 11, 29, 10);
    final retry = _retry(
      retryAt: clock.add(const Duration(minutes: 2)),
      startedAt: clock,
    );
    await tester.pumpWidget(
      _app(
        RetryCountdown(
          retryAt: retry.retryAt,
          startedAt: retry.startedAt,
          ringSize: 30,
          textStyle: const TextStyle(),
          clock: () => clock,
        ),
      ),
    );
    expect(find.text('02:00'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(RetryCountdown),
        matching: find.byType(CustomPaint),
      ),
      findsWidgets,
    );

    // Nửa đường: vòng nhận nhịp 250 ms, chữ đổi sang 01:00
    clock = clock.add(const Duration(minutes: 1));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('01:00'), findsOneWidget);

    // Rời cây thì Timer phải được hủy, không còn timer treo
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('bảng cấu hình gửi đúng giá trị đã sửa', (tester) async {
    ConversationRetryConfig? saved;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => showRetryConfigSheet(
                  context: context,
                  initial: const ConversationRetryConfig(conversationId: 'c5'),
                  onSave: (cfg) async {
                    saved = cfg;
                    return (ok: true, message: 'ok');
                  },
                ),
                child: const Text('mở'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('mở'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextField, 'Khoảng chờ dự phòng (phút)'),
      '12',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Số lần gửi lại tối đa'),
      '4',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Nội dung gửi lại'),
      '  làm tiếp đi  ',
    );
    await tester.tap(
      find.widgetWithText(SwitchListTile, 'Chờ đến khi quota reset'),
    );
    await tester.pump();
    await tester.tap(find.text('Lưu'));
    await tester.pumpAndSettle();

    expect(saved, isNotNull);
    expect(saved!.conversationId, 'c5');
    expect(saved!.intervalMinutes, 12);
    expect(saved!.maxAttempts, 4);
    expect(saved!.prompt, 'làm tiếp đi');
    expect(saved!.useQuotaReset, isFalse);
    expect(saved!.enabled, isFalse);
    // Lưu xong thì đóng bảng
    expect(find.text('Lưu'), findsNothing);
  });

  testWidgets('bảng cấu hình: gửi ngay thành công thì đóng, thất bại thì giữ và báo lỗi',
      (tester) async {
    // Bảng cấu hình cao hơn viewport mặc định của test (800x600), nên đặt viewport đủ cao để nút bấm được
    tester.view.physicalSize = const Size(900, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    var result = (ok: false, message: 'Đang tính giờ gửi lại, thử lại sau vài giây');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => showRetryConfigSheet(
                  context: context,
                  initial: const ConversationRetryConfig(conversationId: 'c7'),
                  pending: _retry(
                    retryAt: DateTime.now().add(const Duration(minutes: 4)),
                  ),
                  onSave: (cfg) async => (ok: true, message: 'ok'),
                  onSendPending: () async => result,
                ),
                child: const Text('mở'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('mở'));
    await _settle(tester);

    await tester.tap(find.text('Gửi ngay'));
    await _settle(tester);
    expect(
      find.text('Đang tính giờ gửi lại, thử lại sau vài giây'),
      findsOneWidget,
    );
    expect(find.text('Lưu'), findsOneWidget);

    result = (ok: true, message: '');
    await tester.tap(find.text('Gửi ngay'));
    await _settle(tester);
    expect(find.text('Lưu'), findsNothing);
  });
}
