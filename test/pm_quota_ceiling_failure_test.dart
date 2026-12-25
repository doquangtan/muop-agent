import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/pm_event_row.dart';

const _desktop = Size(1200, 900);
const _mobile = Size(360, 640);

const _hint =
    'CLI của claude-haiku-5-5-low vừa hết quota. Gọi delegate_quota để xem '
    'còn bao nhiêu, rồi đổi sang CLI KHÁC bằng pm_add_task (replaces) hoặc '
    'chờ quota hồi phục.';

Future<void> _pump(WidgetTester tester, Widget child, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF4C8DFF),
        brightness: Brightness.dark,
      ),
      home: Scaffold(body: SingleChildScrollView(child: child)),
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

Map<String, dynamic> _quotaPayload({String? hint}) => {
  'planTaskId': 'T2',
  'title': 'Viết API',
  'model': 'claude-cli:claude-haiku-5-5-low',
  'failureKind': 'quota_ceiling',
  'error': 'Model bị chặn do quota 5h còn lại dưới mức tối thiểu',
  'options': ['replace', 'skip', 'cancel'],
  'suggestedModels': ['agy:gemini-4-helium-low'],
  'quotaHint': ?hint,
};

void main() {
  test('pmFailureKindLabel: quota_ceiling có nhãn tiếng Việt', () {
    expect(
      pmFailureKindLabel('quota_ceiling'),
      'Quota CLI điều phối dưới mức tối thiểu',
    );
  });

  test('pmFailureKindLabel: các nhãn cũ không đổi', () {
    expect(pmFailureKindLabel('rate_limit'), 'hết quota');
    expect(pmFailureKindLabel('fallback_exhausted'), 'hết model dự phòng');
    expect(pmFailureKindLabel('cli_error'), 'lỗi CLI');
    expect(pmFailureKindLabel('worker_blocked'), 'worker bị chặn');
    expect(pmFailureKindLabel('interrupted'), 'gián đoạn');
    expect(pmFailureKindLabel(''), 'không rõ nguyên nhân');
    expect(pmFailureKindLabel('kind_la'), 'kind_la');
  });

  test('PmEventTaskFailedPayload đọc quotaHint và mặc định rỗng', () {
    final withHint = PmEventTaskFailedPayload.fromJson(
      _quotaPayload(hint: _hint),
    );
    expect(withHint.quotaHint, _hint);

    final without = PmEventTaskFailedPayload.fromJson(_quotaPayload());
    expect(without.quotaHint, '');
  });

  for (final size in [_desktop, _mobile]) {
    final tag = size == _mobile ? 'mobile 360x640' : 'desktop';

    testWidgets('dòng task_failed quota_ceiling hiện quotaHint ($tag)', (
      tester,
    ) async {
      final event = _failed(21, _quotaPayload(hint: _hint));
      await _pump(
        tester,
        PmEventRow(event: event, initiallyExpanded: true),
        size,
      );

      expect(
        find.byKey(const ValueKey('pm-event-quota-hint-21')),
        findsOneWidget,
      );
      expect(find.text(_hint), findsOneWidget);
      expect(
        find.textContaining('Loại lỗi: Quota CLI điều phối dưới mức tối thiểu'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('không có quotaHint thì không có dòng gợi ý thừa ($tag)', (
      tester,
    ) async {
      final event = _failed(22, _quotaPayload());
      await _pump(
        tester,
        PmEventRow(event: event, initiallyExpanded: true),
        size,
      );

      expect(
        find.byKey(const ValueKey('pm-event-quota-hint-22')),
        findsNothing,
      );
      expect(find.textContaining('Gọi delegate_quota'), findsNothing);
      // Nhãn loại lỗi trong chi tiết vẫn hiện như cũ.
      expect(
        find.textContaining('Loại lỗi: Quota CLI điều phối dưới mức tối thiểu'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'failureKind cũ giữ nhãn cũ, không có nhãn quota_ceiling ($tag)',
      (tester) async {
        final event = _failed(23, {
          'planTaskId': 'T1',
          'failureKind': 'rate_limit',
          'error': 'hết quota',
        });
        await _pump(
          tester,
          PmEventRow(event: event, initiallyExpanded: true),
          size,
        );

        expect(find.textContaining('Loại lỗi: hết quota'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('pm-event-quota-hint-23')),
          findsNothing,
        );
        expect(
          find.textContaining('Quota CLI điều phối dưới mức tối thiểu'),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('quotaHint dài bị giới hạn 3 dòng và không tràn ($tag)', (
      tester,
    ) async {
      final longHint = List.filled(
        40,
        'Gợi ý quota dài để kiểm tra việc cắt dòng và không tràn ngang.',
      ).join(' ');
      final event = _failed(24, _quotaPayload(hint: longHint));
      await _pump(
        tester,
        PmEventRow(event: event, initiallyExpanded: true),
        size,
      );

      final hintText = tester.widget<Text>(find.text(longHint));
      expect(hintText.maxLines, 3);
      expect(hintText.overflow, TextOverflow.ellipsis);

      final hintBox = tester.getSize(
        find.byKey(const ValueKey('pm-event-quota-hint-24')),
      );
      expect(hintBox.width, lessThanOrEqualTo(size.width));
      expect(tester.takeException(), isNull);
    });

    testWidgets('mở rộng dòng quota_ceiling rồi thu gọn không lỗi ($tag)', (
      tester,
    ) async {
      final event = _failed(25, _quotaPayload(hint: _hint));
      await _pump(tester, PmEventRow(event: event), size);

      expect(
        find.byKey(const ValueKey('pm-event-quota-hint-25')),
        findsNothing,
      );
      await tester.tap(find.byKey(const ValueKey('pm-event-toggle-25')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('pm-event-quota-hint-25')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('pm-event-toggle-25')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('pm-event-detail-25')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }
}
