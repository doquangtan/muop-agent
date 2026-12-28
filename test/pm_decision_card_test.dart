import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/pm_plan_map_screen.dart';

const _desktop = Size(1400, 900);
const _mobile = Size(360, 640);

PmPlanTask _task(String id, String status, {int wave = 0}) => PmPlanTask(
  id: id,
  title: 'Việc $id',
  role: 'worker',
  prompt: 'p',
  status: status,
  assignedModel: 'claude-cli:claude-haiku-5-5-low',
  wave: wave,
);

PmPlan _plan(List<PmPlanTask> tasks, {String status = 'executing'}) => PmPlan(
  planId: 'p1',
  rootConversationId: 'c1',
  parentConversationId: 'c1',
  projectPath: '/tmp/demo',
  goal: 'Mục tiêu thử nghiệm',
  status: status,
  tasks: tasks,
);

Map<String, dynamic> _planMsg(PmPlan p) => {
  'rootConversationId': p.rootConversationId,
  'plan': {
    'planId': p.planId,
    'rootConversationId': p.rootConversationId,
    'parentConversationId': p.parentConversationId,
    'projectPath': p.projectPath,
    'goal': p.goal,
    'status': p.status,
    'tasks': [
      for (final t in p.tasks)
        {
          'id': t.id,
          'title': t.title,
          'role': t.role,
          'prompt': t.prompt,
          'status': t.status,
          'assignedModel': t.assignedModel,
          'wave': t.wave,
        },
    ],
  },
};

Map<String, dynamic> _decisionEvent(
  int seq,
  List<Map<String, dynamic>> pending, {
  String? deadline,
}) => {
  'parentConversationId': 'c1',
  'event': {
    'seq': seq,
    'parentConversationId': 'c1',
    'planId': 'p1',
    'kind': 'decision_required',
    'createdAt': '2026-12-22T10:00:00Z',
    'payload': {'pending': pending, 'deadlineAt': ?deadline},
  },
};

class _Repo extends DelegationRepository {
  _Repo(this.plan);

  PmPlan plan;
  Completer<void>? rejectGate;
  int rejectCalls = 0;
  int cancelCalls = 0;

  @override
  Future<PmPlan?> fetchLatestPlan(
    String address, {
    String? parentConversationId,
    String? planId,
  }) async => plan;

  @override
  Future<PmEventsResponse> fetchEvents(
    String address, {
    required String parentConversationId,
  }) async => const PmEventsResponse(ok: true);

  @override
  Future<List<String>> fetchAvailableModels(String address) async => const [];

  @override
  Future<({PmPlan? plan, String? error})> rejectPlan(
    String address, {
    required String planId,
    String reason = '',
  }) async {
    rejectCalls++;
    final g = rejectGate;
    if (g != null) await g.future;
    plan = _plan(plan.tasks, status: 'cancelled');
    return (plan: plan, error: null);
  }

  @override
  Future<({PmPlan? plan, String? error})> cancelPlan(
    String address, {
    required String planId,
    String reason = '',
  }) async {
    cancelCalls++;
    final g = rejectGate;
    if (g != null) await g.future;
    plan = _plan(plan.tasks, status: 'cancelled');
    return (plan: plan, error: null);
  }
}

ThemeData _theme() => buildAppTheme(
  seedColor: const Color(0xFF4C8DFF),
  brightness: Brightness.dark,
);

void _setSize(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
}

class _Harness {
  _Harness(this.repo);

  final _Repo repo;
  final events = StreamController<dynamic>.broadcast();
  final plans = StreamController<dynamic>.broadcast();

  Widget build({bool disableAnimations = false}) => MaterialApp(
    theme: _theme(),
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(disableAnimations: disableAnimations),
      child: child!,
    ),
    home: PmPlanMapScreen(
      serverAddress: 'localhost:8787',
      initialPlan: repo.plan,
      repository: repo,
      planStream: plans.stream,
      childStream: const Stream<dynamic>.empty(),
      eventStream: events.stream,
      connectEvents: const Stream<void>.empty(),
    ),
  );

  Future<void> dispose() async {
    await events.close();
    await plans.close();
  }
}

Finder get _card => find.byKey(const Key('pm-decision-card'));
Finder get _toggle => find.byKey(const Key('pm-decision-toggle'));
Finder get _details => find.byKey(const Key('pm-decision-details'));
Finder get _cancel => find.byKey(const Key('pm-decision-cancel-plan'));

/// Chiều cao phần nền của thẻ (không tính margin ngoài của Container).
double _cardHeight(WidgetTester tester) => tester
    .getSize(
      find.descendant(of: _card, matching: find.byType(DecoratedBox)).first,
    )
    .height;

VoidCallback? _onPressed(WidgetTester tester) {
  final w = tester.widget(_cancel);
  return w is IconButton ? w.onPressed : (w as ButtonStyleButton).onPressed;
}

void main() {
  for (final (tag, size) in [
    ('desktop', _desktop),
    ('mobile 360x640', _mobile),
  ]) {
    group('Thẻ Cần quyết định gọn ($tag)', () {
      Future<_Harness> open(
        WidgetTester tester,
        PmPlan plan, {
        bool disableAnimations = false,
      }) async {
        _setSize(tester, size);
        final h = _Harness(_Repo(plan));
        addTearDown(h.dispose);
        await tester.pumpWidget(h.build(disableAnimations: disableAnimations));
        await tester.pumpAndSettle();
        return h;
      }

      testWidgets(
        'hiện khi task trong pending còn failed; thu gọn một hàng ≤ 56 px',
        (tester) async {
          final h = await open(
            tester,
            _plan([_task('T1', 'completed'), _task('T2', 'failed')]),
          );
          h.events.add(
            _decisionEvent(5, [
              {
                'planTaskId': 'T2',
                'failureKind': 'rate_limit',
                'error': 'Hết quota 5h của Claude. ' * 8,
              },
            ]),
          );
          await tester.pumpAndSettle();

          expect(_card, findsOneWidget);
          expect(
            find.textContaining('Cần quyết định · T2 hết quota'),
            findsOneWidget,
          );
          expect(_cardHeight(tester), lessThanOrEqualTo(56));
          expect(_details, findsNothing);
          expect(find.textContaining('Hết quota 5h'), findsNothing);
          expect(tester.takeException(), isNull);
        },
      );

      testWidgets(
        'tự ẩn khi PM thay T2 bằng T2b đang chạy (plan đổi qua socket)',
        (tester) async {
          final h = await open(
            tester,
            _plan([_task('T1', 'completed'), _task('T2', 'failed')]),
          );
          h.events.add(
            _decisionEvent(
              5,
              [
                {'planTaskId': 'T2', 'failureKind': 'rate_limit'},
              ],
              deadline: DateTime.now()
                  .toUtc()
                  .add(const Duration(minutes: 5))
                  .toIso8601String(),
            ),
          );
          await tester.pumpAndSettle();
          expect(_card, findsOneWidget);

          // Không có sự kiện đóng nào: chỉ plan đổi (T2 superseded, T2b running)
          h.plans.add(
            _planMsg(
              _plan([
                _task('T1', 'completed'),
                _task('T2', 'superseded'),
                _task('T2b', 'running', wave: 1),
              ]),
            ),
          );
          await tester.pumpAndSettle();
          expect(_card, findsNothing);
          expect(find.byKey(const Key('pm-decision-countdown')), findsNothing);
          expect(tester.takeException(), isNull);
        },
      );

      for (final resolved in ['skipped', 'running', 'completed', 'cancelled']) {
        testWidgets('ẩn khi task đã $resolved', (tester) async {
          final h = await open(
            tester,
            _plan([_task('T1', 'completed'), _task('T2', 'failed')]),
          );
          h.events.add(
            _decisionEvent(5, [
              {'planTaskId': 'T2', 'failureKind': 'cli_error'},
            ]),
          );
          await tester.pumpAndSettle();
          expect(_card, findsOneWidget);
          h.plans.add(
            _planMsg(_plan([_task('T1', 'completed'), _task('T2', resolved)])),
          );
          await tester.pumpAndSettle();
          expect(_card, findsNothing);
        });
      }

      testWidgets('còn 1 trong 2 mục thì chỉ liệt kê mục còn lại', (
        tester,
      ) async {
        final h = await open(
          tester,
          _plan([
            _task('T1', 'completed'),
            _task('T2', 'failed'),
            _task('T3', 'blocked'),
          ]),
        );
        h.events.add(
          _decisionEvent(5, [
            {
              'planTaskId': 'T2',
              'failureKind': 'rate_limit',
              'error': 'loi-hai',
            },
            {
              'planTaskId': 'T3',
              'failureKind': 'worker_blocked',
              'error': 'loi-ba',
            },
          ]),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('2 task cần quyết định'), findsOneWidget);

        h.plans.add(
          _planMsg(
            _plan([
              _task('T1', 'completed'),
              _task('T2', 'superseded'),
              _task('T3', 'blocked'),
            ]),
          ),
        );
        await tester.pumpAndSettle();
        expect(_card, findsOneWidget);
        expect(find.textContaining('Cần quyết định · T3'), findsOneWidget);
        await tester.tap(_toggle);
        await tester.pumpAndSettle();
        expect(find.textContaining('loi-ba'), findsOneWidget);
        expect(find.textContaining('loi-hai'), findsNothing);
        expect(tester.takeException(), isNull);
      });

      testWidgets(
        'bấm hàng mở rộng tại chỗ rồi thu lại; danh sách dài cuộn, không tràn',
        (tester) async {
          final tasks = [
            _task('T1', 'completed'),
            for (var i = 2; i <= 9; i++) _task('T$i', 'failed'),
          ];
          final h = await open(tester, _plan(tasks));
          h.events.add(
            _decisionEvent(5, [
              for (var i = 2; i <= 9; i++)
                {
                  'planTaskId': 'T$i',
                  'failureKind': 'cli_error',
                  'error': 'Lỗi rất dài số $i ' * 40,
                },
            ]),
          );
          await tester.pumpAndSettle();
          final collapsed = _cardHeight(tester);

          await tester.tap(_toggle);
          await tester.pumpAndSettle();
          expect(_details, findsOneWidget);
          expect(
            find.text(
              'Model chính đang quyết định; bạn chỉ xem — có thể hủy plan nếu cần.',
            ),
            findsOneWidget,
          );
          final expanded = _cardHeight(tester);
          expect(expanded, greaterThan(collapsed));
          // Phần chi tiết tối đa ~35% chiều cao màn hình
          expect(
            tester.getSize(_details).height,
            lessThanOrEqualTo(size.height * 0.35 + 0.5),
          );

          await tester.tap(_toggle);
          await tester.pumpAndSettle();
          expect(_details, findsNothing);
          expect(_cardHeight(tester), collapsed);
          expect(tester.takeException(), isNull);
        },
      );

      testWidgets(
        'nút Hủy plan bận ngay, khóa nút, gọi đúng callback rồi đối soát',
        (tester) async {
          final h = await open(
            tester,
            _plan([_task('T1', 'completed'), _task('T2', 'failed')]),
          );
          h.repo.rejectGate = Completer<void>();
          h.events.add(
            _decisionEvent(5, [
              {'planTaskId': 'T2', 'failureKind': 'cli_error'},
            ]),
          );
          await tester.pumpAndSettle();
          expect(_onPressed(tester), isNotNull);

          await tester.tap(_cancel);
          await tester.pump();
          // Phản hồi ngay, trước khi máy chủ trả lời; thẻ chưa biến mất
          expect(find.text('Đang hủy kế hoạch…'), findsWidgets);
          expect(_onPressed(tester), isNull);
          expect(_card, findsOneWidget);
          expect(h.repo.cancelCalls, 1);
          expect(_cardHeight(tester), lessThanOrEqualTo(56));

          h.repo.rejectGate!.complete();
          await tester.pumpAndSettle();
          expect(h.repo.cancelCalls, 1);
          expect(_card, findsNothing);
          expect(tester.takeException(), isNull);
        },
      );

      testWidgets('đếm ngược hết hạn không tràn một hàng', (tester) async {
        final h = await open(
          tester,
          _plan([_task('T1', 'completed'), _task('T2', 'failed')]),
        );
        h.events.add(
          _decisionEvent(
            5,
            [
              {'planTaskId': 'T2', 'failureKind': 'fallback_exhausted'},
            ],
            deadline: DateTime.now()
                .toUtc()
                .subtract(const Duration(minutes: 1))
                .toIso8601String(),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Đã hết thời gian chờ'), findsOneWidget);
        expect(_cardHeight(tester), lessThanOrEqualTo(56));
        expect(tester.takeException(), isNull);
      });

      testWidgets('reduce motion: thẻ ẩn ngay không cần chờ animation', (
        tester,
      ) async {
        final h = await open(
          tester,
          _plan([_task('T1', 'completed'), _task('T2', 'failed')]),
          disableAnimations: true,
        );
        h.events.add(
          _decisionEvent(5, [
            {'planTaskId': 'T2', 'failureKind': 'cli_error'},
          ]),
        );
        await tester.pump();
        await tester.pump();
        expect(_card, findsOneWidget);

        h.plans.add(
          _planMsg(_plan([_task('T1', 'completed'), _task('T2', 'skipped')])),
        );
        await tester.pump();
        await tester.pump();
        expect(_card, findsNothing);
        expect(tester.takeException(), isNull);
      });
    });
  }
}
