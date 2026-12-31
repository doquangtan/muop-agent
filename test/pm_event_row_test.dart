import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/pm_event_row.dart';

const _desktop = Size(1200, 900);
const _mobile = Size(360, 640);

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

PmEvent _ev(int seq, String kind, [Map<String, dynamic> payload = const {}]) =>
    PmEvent(
      seq: seq,
      parentConversationId: 'c1',
      planId: 'p1',
      kind: kind,
      createdAt: '2026-12-22T10:00:0${seq % 10}Z',
      payload: payload,
    );

void main() {
  // Mỗi kind → nhãn tiếng Việt hiển thị trong dòng sự kiện.
  final cases = <({PmEvent event, String label})>[
    (event: _ev(1, 'plan_approved'), label: 'Đã duyệt kế hoạch'),
    (
      event: _ev(90, 'health_check', {
        'runningCount': 2,
        'stalledTasks': <String>[],
      }),
      label: 'Kiểm tra sức khỏe task: 2 đang chạy, bình thường',
    ),
    (
      event: _ev(91, 'health_check', {
        'runningCount': 3,
        'stalledTasks': ['T1', 'T3'],
      }),
      label: 'Kiểm tra sức khỏe task: 3 đang chạy, 2 nghi đứng (T1, T3)',
    ),
    (
      event: _ev(2, 'plan_rejected', {'reason': 'quá rộng'}),
      label: 'Đã từ chối kế hoạch: quá rộng',
    ),
    (
      event: _ev(3, 'task_started', {
        'planTaskId': 'T1',
        'model': 'claude-cli:claude-haiku-5-5-low',
      }),
      label: 'T1 bắt đầu · Claude Haiku 5.5 (Low)',
    ),
    (
      event: _ev(4, 'task_completed', {
        'planTaskId': 'T1',
        'model': 'agy:gemini-x',
        'filesModified': ['a.py', 'b.py'],
      }),
      label: 'T1 xong · Gemini X · 2 file',
    ),
    (
      event: _ev(5, 'task_failed', {
        'planTaskId': 'T2',
        'failureKind': 'rate_limit',
      }),
      label: 'T2 lỗi: hết quota',
    ),
    (
      event: _ev(6, 'task_blocked', {
        'planTaskId': 'T3',
        'failureKind': 'worker_blocked',
      }),
      label: 'T3 bị chặn: worker bị chặn',
    ),
    (
      event: _ev(7, 'task_fallback', {
        'planTaskId': 'T2',
        'fromModel': 'agy:a',
        'toModel': 'claude-cli:b',
      }),
      label: 'T2 chuyển model: A → B',
    ),
    (event: _ev(8, 'task_cancelled', {'planTaskId': 'T2'}), label: 'T2 đã hủy'),
    (
      event: _ev(9, 'task_superseded', {'planTaskId': 'T2'}),
      label: 'T2 đã thay thế',
    ),
    (
      event: _ev(10, 'task_skipped', {'planTaskId': 'T3'}),
      label: 'T3 đã bỏ qua',
    ),
    (
      event: _ev(11, 'decision_required', {
        'pending': [
          {'planTaskId': 'T2', 'failureKind': 'cli_error'},
        ],
      }),
      label: 'Đang chờ model chính quyết định (1 task)',
    ),
    (
      event: _ev(12, 'verify_requested', {'round': 2, 'maxVerifyRounds': 3}),
      label: 'Đang kiểm chứng · vòng 2/3',
    ),
    (
      event: _ev(13, 'plan_closed', {'verdict': 'pass'}),
      label: 'Đã đóng kế hoạch · Đạt',
    ),
    (
      event: _ev(14, 'plan_closed', {'verdict': 'unresolved'}),
      label: 'Đã đóng kế hoạch · Chưa giải quyết',
    ),
    (event: _ev(15, 'kind_la'), label: 'Sự kiện PM (kind_la)'),
  ];

  for (final size in [_desktop, _mobile]) {
    final tag = size == _mobile ? 'mobile 360x640' : 'desktop';

    testWidgets('PmEventRow hiện nhãn tiếng Việt cho mọi kind ($tag)', (
      tester,
    ) async {
      for (final c in cases) {
        await _pump(tester, PmEventRow(event: c.event), size);
        expect(
          find.text(c.label),
          findsOneWidget,
          reason: 'kind ${c.event.kind}',
        );
        expect(tester.takeException(), isNull, reason: 'kind ${c.event.kind}');
      }
    });

    testWidgets('PmEventRow mở và thu gọn chi tiết task_failed ($tag)', (
      tester,
    ) async {
      final event = _ev(5, 'task_failed', {
        'planTaskId': 'T2',
        'title': 'Viết API',
        'failureKind': 'cli_error',
        'error': 'CLI thoát mã 1',
        'retriesUsed': 2,
        'maxTaskRetries': 2,
        'options': ['resume', 'replace', 'skip', 'cancel'],
      });
      await _pump(tester, PmEventRow(event: event), size);

      expect(find.byKey(const ValueKey('pm-event-detail-5')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('pm-event-toggle-5')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('pm-event-detail-5')), findsOneWidget);
      expect(find.textContaining('CLI thoát mã 1'), findsOneWidget);
      expect(find.textContaining('2/2'), findsOneWidget);
      expect(find.textContaining('resume, replace, skip, cancel'),
          findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('pm-event-toggle-5')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('pm-event-detail-5')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('PmEventRow hiện báo cáo của task_completed ($tag)', (
      tester,
    ) async {
      final event = _ev(4, 'task_completed', {
        'planTaskId': 'T1',
        'summary': 'Xong calc.py',
        'durationSecs': 42,
        'report': {
          'status': 'done',
          'summary': 'Đã viết calc.py',
          'filesChanged': ['calc.py'],
          'checks': ['python3 -m py_compile calc.py'],
          'issues': ['không có test'],
        },
      });
      await _pump(
        tester,
        PmEventRow(event: event, initiallyExpanded: true),
        size,
      );
      expect(find.textContaining('Xong calc.py'), findsOneWidget);
      expect(find.textContaining('42 giây'), findsOneWidget);
      expect(find.textContaining('python3 -m py_compile calc.py'),
          findsOneWidget);
      expect(find.textContaining('không có test'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('PmEventRow không có chi tiết thì không có nút mở ($tag)', (
      tester,
    ) async {
      await _pump(tester, PmEventRow(event: _ev(1, 'plan_approved')), size);
      expect(find.byIcon(Icons.expand_more_rounded), findsNothing);
      await tester.tap(find.byKey(const ValueKey('pm-event-toggle-1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('pm-event-detail-1')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('PmEventRow payload hỏng không crash ($tag)', (tester) async {
      // JSON không phải JSON
      await _pump(tester, const PmEventRow(stepContent: '{không phải json'), size);
      expect(find.byKey(const Key('pm-event-parse-error')), findsOneWidget);
      expect(find.text('Không đọc được dữ liệu sự kiện PM.'), findsOneWidget);

      // JSON hợp lệ nhưng sai kiểu
      await _pump(tester, const PmEventRow(stepContent: '"chuỗi"'), size);
      expect(find.byKey(const Key('pm-event-parse-error')), findsOneWidget);

      // Mảng rỗng và nội dung rỗng
      await _pump(tester, const PmEventRow(stepContent: '[]'), size);
      expect(find.byKey(const Key('pm-event-empty')), findsOneWidget);
      expect(find.text('Không có sự kiện PM.'), findsOneWidget);
      await _pump(tester, const PmEventRow(stepContent: ''), size);
      expect(find.byKey(const Key('pm-event-empty')), findsOneWidget);

      // Payload sai kiểu: field là chuỗi/số/list thay vì object/list
      final weird = jsonEncode([
        {
          'seq': 'abc',
          'kind': 'task_failed',
          'payload': {
            'failureKind': 123,
            'error': ['a', 'b'],
            'partial': 'không phải map',
            'options': 'x',
          },
        },
        {
          'seq': 2,
          'kind': 'decision_required',
          'payload': {'pending': 'không phải list', 'deadlineAt': 'hôm qua'},
        },
        {
          'seq': 3,
          'kind': 'task_completed',
          'payload': {'report': 5, 'filesModified': 'x', 'durationSecs': 'y'},
        },
        {'seq': 4, 'kind': 'verify_requested', 'payload': null},
        'phần tử rác',
      ]);
      await _pump(
        tester,
        PmEventRow(stepContent: weird, initiallyExpanded: true),
        size,
      );
      expect(find.byKey(const Key('pm-event-group')), findsOneWidget);
      expect(find.text('4 sự kiện PM'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('PmEventRow nhiều sự kiện gộp nhóm theo stepIndex ($tag)', (
      tester,
    ) async {
      final raw = jsonEncode([
        {'seq': 1, 'kind': 'plan_approved'},
        {'seq': 2, 'kind': 'task_started', 'payload': {'planTaskId': 'T1'}},
      ]);
      await _pump(tester, PmEventRow(stepContent: raw, stepIndex: 7), size);
      expect(find.byKey(const ValueKey('pm-event-group-7')), findsOneWidget);
      expect(find.text('2 sự kiện PM'), findsOneWidget);
      expect(find.text('Đã duyệt kế hoạch'), findsOneWidget);
      expect(find.text('T1 bắt đầu'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  // Payload đúng như server ghi (server/src/delegation/mod.rs:1239, plan.rs:686).
  // Hai test dưới đây ghi lại lệch giữa Dart (T5) và server.
  testWidgets(
    'task_fallback theo payload thật của server ({from, to, reason}) hiện mũi tên model',
    (tester) async {
      await _pump(
        tester,
        PmEventRow(
          event: PmEvent(
            seq: 20,
            parentConversationId: 'c1',
            planId: 'p1',
            kind: 'task_fallback',
            taskId: 'dt-123',
            payload: const {
              'from': 'agy:gemini-a',
              'to': 'claude-cli:claude-haiku-5-5-low',
              'reason': 'hết quota',
            },
          ),
        ),
        _desktop,
      );
      // Hiện tại chỉ hiện "dt-123 chuyển model" vì Dart đọc fromModel/toModel.
      expect(find.textContaining('Gemini A → Claude Haiku 5.5 (Low)'),
          findsOneWidget);
    },
    // Lỗi T5: delegation_models.dart `displayLabel` (case task_fallback) đọc
    // fromModel/oldModel/toModel/model, server gửi from/to/reason.
  );

  testWidgets(
    'verify_requested theo payload thật của server (tasks là mảng object) không in map thô',
    (tester) async {
      await _pump(
        tester,
        PmEventRow(
          event: _ev(21, 'verify_requested', {
            'round': 1,
            'maxVerifyRounds': 3,
            'tasks': [
              {
                'planTaskId': 'T1',
                'title': 'Viết API',
                'status': 'completed',
                'summary': 'xong',
                'filesModified': ['a.py'],
              },
            ],
          }),
          initiallyExpanded: true,
        ),
        _desktop,
      );
      expect(find.textContaining('{planTaskId'), findsNothing);
      expect(find.textContaining('T1'), findsWidgets);
    },
    // Lỗi T5: PmEventVerifyRequestedPayload.tasks dùng _stringListOf nên in
    // "{planTaskId: T1, title: ...}" thay vì tên task; server gửi mảng object.
  );
}
