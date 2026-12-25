import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/pm_event_row.dart';

const _desktop = Size(1200, 900);
const _mobile = Size(360, 640);
const _compact = Size(320, 568);

const _fixHint =
    'Gọi pm_add_task để giao worker sửa theo khuyến nghị, hoặc bỏ qua nếu không chặn.';

Future<void> _pump(
  WidgetTester tester,
  Widget child,
  Size size, {
  bool disableAnimations = false,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF4C8DFF),
        brightness: Brightness.dark,
      ),
      home: MediaQuery(
        data: MediaQueryData(
          size: size,
          disableAnimations: disableAnimations,
        ),
        child: Scaffold(body: SingleChildScrollView(child: child)),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

PmEvent _failed(int seq, Map<String, dynamic> payload) => PmEvent(
  seq: seq,
  parentConversationId: 'c1',
  planId: 'p1',
  kind: 'task_failed',
  createdAt: '2026-12-25T10:00:0${seq % 10}Z',
  payload: payload,
);

Map<String, dynamic> _testFailedPayload({
  Object? recommendations,
  Object? fixHint,
  bool includeRecommendations = true,
  bool includeFixHint = true,
}) => {
  'planTaskId': 'T6',
  'title': 'Kiểm thử giao diện',
  'model': 'claude-cli:claude-haiku-5-5-low',
  'failureKind': 'test_failed',
  'error': '2 ca kiểm thử thất bại',
  'options': ['replace', 'skip', 'cancel', 'resume'],
  'report': {
    'issues': ['Nút Lưu bị tràn ở 360px'],
    'recommendations': ['Thu gọn padding nút Lưu'],
  },
  if (includeRecommendations) 'recommendations': recommendations,
  if (includeFixHint) 'fixHint': fixHint,
};

void main() {
  test('pmFailureKindLabel: test_failed có nhãn tiếng Việt', () {
    expect(pmFailureKindLabel('test_failed'), 'Tester phát hiện lỗi');
  });

  test('pmFailureKindLabel: quota_ceiling và nhãn cũ không đổi', () {
    expect(
      pmFailureKindLabel('quota_ceiling'),
      'Quota CLI điều phối dưới mức tối thiểu',
    );
    expect(pmFailureKindLabel('rate_limit'), 'hết quota');
    expect(pmFailureKindLabel('fallback_exhausted'), 'hết model dự phòng');
    expect(pmFailureKindLabel('cli_error'), 'lỗi CLI');
    expect(pmFailureKindLabel('worker_blocked'), 'worker bị chặn');
    expect(pmFailureKindLabel('interrupted'), 'gián đoạn');
    expect(pmFailureKindLabel(''), 'không rõ nguyên nhân');
    expect(pmFailureKindLabel('kind_la'), 'kind_la');
  });

  test('PmEventTaskFailedPayload parse recommendations và fixHint an toàn', () {
    final parsed = PmEventTaskFailedPayload.fromJson(
      _testFailedPayload(
        recommendations: [
          '  Sửa padding nút Lưu  ',
          '',
          '   ',
          123,
          null,
          {'bad': true},
          'Kiểm tra lại trạng thái bận',
        ],
        fixHint: '  $_fixHint  ',
      ),
    );
    expect(parsed.recommendations, [
      'Sửa padding nút Lưu',
      'Kiểm tra lại trạng thái bận',
    ]);
    expect(parsed.fixHint, _fixHint);

    final missing = PmEventTaskFailedPayload.fromJson(
      _testFailedPayload(
        includeRecommendations: false,
        includeFixHint: false,
      ),
    );
    expect(missing.recommendations, isEmpty);
    expect(missing.fixHint, '');

    final wrongType = PmEventTaskFailedPayload.fromJson(
      _testFailedPayload(
        recommendations: 'không phải mảng',
        fixHint: 42,
      ),
    );
    expect(wrongType.recommendations, isEmpty);
    expect(wrongType.fixHint, '');
  });

  for (final size in [_desktop, _mobile, _compact]) {
    final tag = size == _mobile
        ? 'mobile 360x640'
        : size == _compact
        ? 'compact 320x568'
        : 'desktop';

    testWidgets('dòng test_failed hiện nhãn, khuyến nghị và fixHint ($tag)', (
      tester,
    ) async {
      final event = _failed(
        31,
        _testFailedPayload(
          recommendations: ['Sửa lỗi tràn ngang', 'Bổ sung test 360px'],
          fixHint: _fixHint,
        ),
      );
      await _pump(
        tester,
        PmEventRow(event: event, initiallyExpanded: true),
        size,
      );

      expect(find.text('T6 lỗi: Tester phát hiện lỗi'), findsOneWidget);
      expect(
        find.textContaining('Loại lỗi: Tester phát hiện lỗi'),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('pm-event-recommendations-31')),
        findsOneWidget,
      );
      expect(find.text('Sửa lỗi tràn ngang'), findsOneWidget);
      expect(find.text('Bổ sung test 360px'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('pm-event-recommendations-toggle-31')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('pm-event-fix-hint-31')), findsOneWidget);
      expect(find.text(_fixHint), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'nhiều hơn 3 khuyến nghị chỉ hiện 3 đầu, mở rộng tại chỗ rồi thu gọn ($tag)',
      (tester) async {
        final recs = [
          'Khuyến nghị 1: sửa bố cục header',
          'Khuyến nghị 2: kiểm tra độ tương phản chữ',
          'Khuyến nghị 3: thêm trạng thái rỗng tiếng Việt',
          'Khuyến nghị 4: xử lý timeout khi mất mạng',
          'Khuyến nghị 5: thêm test cho màn 320px',
        ];
        final event = _failed(
          32,
          _testFailedPayload(recommendations: recs, fixHint: _fixHint),
        );
        await _pump(
          tester,
          PmEventRow(event: event, initiallyExpanded: true),
          size,
        );

        expect(find.text(recs[0]), findsOneWidget);
        expect(find.text(recs[1]), findsOneWidget);
        expect(find.text(recs[2]), findsOneWidget);
        expect(find.text(recs[3]), findsNothing);
        expect(find.text(recs[4]), findsNothing);
        expect(find.text('Xem thêm 2 khuyến nghị'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('pm-event-recommendations-toggle-32')),
        );
        await tester.pumpAndSettle();

        expect(find.text(recs[3]), findsOneWidget);
        expect(find.text(recs[4]), findsOneWidget);
        expect(find.text('Thu gọn'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('pm-event-recommendations-toggle-32')),
        );
        await tester.pumpAndSettle();

        expect(find.text(recs[3]), findsNothing);
        expect(find.text(recs[4]), findsNothing);
        expect(find.text('Xem thêm 2 khuyến nghị'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('thiếu recommendations thì không hiện khối khuyến nghị ($tag)', (
      tester,
    ) async {
      final event = _failed(
        33,
        _testFailedPayload(
          includeRecommendations: false,
          includeFixHint: false,
        ),
      );
      await _pump(
        tester,
        PmEventRow(event: event, initiallyExpanded: true),
        size,
      );

      expect(
        find.byKey(const ValueKey('pm-event-recommendations-33')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('pm-event-fix-hint-33')), findsNothing);
      expect(
        find.textContaining('Loại lỗi: Tester phát hiện lỗi'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('khuyến nghị dài bị cắt 2 dòng và không tràn ($tag)', (
      tester,
    ) async {
      final longRec = List.filled(
        20,
        'Khuyến nghị rất dài để kiểm tra ellipsis hai dòng trên màn hẹp.',
      ).join(' ');
      final event = _failed(
        34,
        _testFailedPayload(recommendations: [longRec], fixHint: _fixHint),
      );
      await _pump(
        tester,
        PmEventRow(event: event, initiallyExpanded: true),
        size,
      );

      final text = tester.widget<Text>(find.text(longRec));
      expect(text.maxLines, 2);
      expect(text.overflow, TextOverflow.ellipsis);
      expect(tester.takeException(), isNull);
    });

    testWidgets('failureKind khác (quota_ceiling) không đổi ($tag)', (
      tester,
    ) async {
      final event = _failed(35, {
        'planTaskId': 'T2',
        'title': 'Viết API',
        'model': 'claude-cli:claude-haiku-5-5-low',
        'failureKind': 'quota_ceiling',
        'error': 'Model bị chặn do quota 5h còn lại dưới mức tối thiểu',
        'quotaHint': 'Gọi delegate_quota để xem hạn mức.',
      });
      await _pump(
        tester,
        PmEventRow(event: event, initiallyExpanded: true),
        size,
      );

      expect(
        find.textContaining('Loại lỗi: Quota CLI điều phối dưới mức tối thiểu'),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('pm-event-quota-hint-35')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('pm-event-recommendations-35')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('pm-event-fix-hint-35')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('tôn trọng reduceMotion khi mở rộng khuyến nghị', (tester) async {
    final recs = ['Mục 1', 'Mục 2', 'Mục 3', 'Mục 4'];
    final event = _failed(
      36,
      _testFailedPayload(recommendations: recs, includeFixHint: false),
    );
    await _pump(
      tester,
      PmEventRow(event: event, initiallyExpanded: true),
      _mobile,
      disableAnimations: true,
    );

    expect(find.byType(AnimatedSize), findsNothing);

    await tester.tap(
      find.byKey(const ValueKey('pm-event-recommendations-toggle-36')),
    );
    await tester.pump();
    expect(find.text('Mục 4'), findsOneWidget);
    expect(find.text('Thu gọn'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey('pm-event-recommendations-toggle-36')),
    );
    await tester.pump();
    expect(find.text('Mục 4'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
