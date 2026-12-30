import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/pm_plan_banner_card.dart';
import 'package:muop_agent/features/delegation/presentation/pm_plan_map_screen.dart';

const _desktop = Size(1400, 900);
const _mobile = Size(360, 640);

PmPlanTask _task(String id, String status, {int wave = 0, int retries = 0}) =>
    PmPlanTask(
      id: id,
      title: 'Việc $id',
      role: 'worker',
      prompt: 'p',
      status: status,
      assignedModel: 'claude-cli:claude-haiku-5-5-low',
      wave: wave,
      retriesUsed: retries,
    );

PmPlan _plan(String status, {List<PmPlanTask>? tasks, int verifyRound = 0}) =>
    PmPlan(
      planId: 'p1',
      rootConversationId: 'c1',
      parentConversationId: 'c1',
      projectPath: '/tmp/demo',
      goal: 'Mục tiêu thử nghiệm',
      status: status,
      verifyRound: verifyRound,
      tasks:
          tasks ??
          [
            _task('T1', 'completed'),
            _task('T2', 'blocked'),
            _task('T3', 'superseded'),
            _task('T4', 'skipped'),
          ],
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
    'verifyRound': p.verifyRound,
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
          'retriesUsed': t.retriesUsed,
        },
    ],
  },
};

Map<String, dynamic> _eventMsg(
  int seq,
  String kind, [
  Map<String, dynamic> payload = const {},
]) => {
  'parentConversationId': 'c1',
  'event': {
    'seq': seq,
    'parentConversationId': 'c1',
    'planId': 'p1',
    'kind': kind,
    'createdAt': '2026-12-22T10:00:00Z',
    'payload': payload,
  },
};

class _FakeRepo extends DelegationRepository {
  _FakeRepo(this.plan);

  PmPlan plan;
  Completer<void>? rejectGate;
  int rejectCalls = 0;
  int cancelCalls = 0;
  int fetchPlanCalls = 0;

  @override
  Future<PmPlan?> fetchLatestPlan(
    String address, {
    String? parentConversationId,
    String? planId,
  }) async {
    fetchPlanCalls++;
    return plan;
  }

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
    plan = _plan('cancelled', tasks: plan.tasks);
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
    plan = _plan('cancelled', tasks: plan.tasks);
    return (plan: plan, error: null);
  }
}

void _setSize(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
}

ThemeData _theme() => buildAppTheme(
  seedColor: const Color(0xFF4C8DFF),
  brightness: Brightness.dark,
);

void main() {
  test('PmPlan.statusLabel và cờ trạng thái cho executing, verifying, needs_fix, unresolved', () {
    expect(
      _plan('verifying', verifyRound: 2).statusLabel,
      'Đang kiểm chứng (vòng 2)',
    );
    expect(_plan('verifying').statusLabel, 'Đang kiểm chứng');
    expect(_plan('needs_fix').statusLabel, 'Cần sửa');
    expect(_plan('unresolved').statusLabel, 'Chưa giải quyết');
    expect(_plan('verifying').isActive, isTrue);
    expect(_plan('needs_fix').isActive, isTrue);
    expect(_plan('unresolved').isActive, isFalse);
    final p = _plan('executing');
    expect(p.statusLabel, 'Hoàn thành 1/4');
    final pRunning = _plan(
      'executing',
      tasks: [
        _task('T1', 'completed'),
        _task('T2', 'running'),
        _task('T3', 'running'),
        _task('T4', 'planned'),
      ],
    );
    expect(pRunning.statusLabel, 'Hoàn thành 1/4 · Đang thực thi 2');
    expect(p.isChatLocking, isTrue);
    expect(_plan('pending_approval').isChatLocking, isFalse);
    expect(_plan('completed').isChatLocking, isFalse);
    expect(p.lockTotalCount, 3);
    expect(p.lockCompletedCount, 2);
    expect(p.blockedCount, 1);
    expect(p.supersededCount, 1);
    expect(p.skippedCount, 1);
    expect(pmTaskStatusLabel('blocked'), 'Bị chặn');
    expect(pmTaskStatusLabel('superseded'), 'Đã thay thế');
    expect(pmTaskStatusLabel('skipped'), 'Đã bỏ qua');
  });

  for (final size in [_desktop, _mobile]) {
    final tag = size == _mobile ? 'mobile 360x640' : 'desktop';

    testWidgets(
      'sơ đồ hiện huy hiệu blocked/superseded/skipped trên node ($tag)',
      (tester) async {
        _setSize(tester, size);
        final repo = _FakeRepo(_plan('executing'));
        await tester.pumpWidget(
          MaterialApp(
            theme: _theme(),
            home: PmPlanMapScreen(
              serverAddress: 'localhost:8787',
              initialPlan: repo.plan,
              repository: repo,
              planStream: const Stream<dynamic>.empty(),
              childStream: const Stream<dynamic>.empty(),
              eventStream: const Stream<dynamic>.empty(),
              connectEvents: const Stream<void>.empty(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        String statusOf(String id) => tester
            .widget<Text>(find.byKey(ValueKey('pm-plan-node-status-$id')))
            .data!;
        expect(statusOf('T1'), 'Hoàn tất');
        expect(statusOf('T2'), 'Bị chặn');
        expect(statusOf('T3'), 'Đã thay thế');
        expect(statusOf('T4'), 'Đã bỏ qua');
        expect(find.byIcon(Icons.block_rounded), findsWidgets);
        expect(find.byIcon(Icons.autorenew_rounded), findsWidgets);
        expect(find.byIcon(Icons.skip_next_rounded), findsWidgets);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'nút kiểm chứng đổi nhãn verifying → needs_fix → unresolved tại chỗ ($tag)',
      (tester) async {
        _setSize(tester, size);
        final repo = _FakeRepo(_plan('verifying', verifyRound: 1));
        final planCtrl = StreamController<dynamic>.broadcast();
        addTearDown(planCtrl.close);
        await tester.pumpWidget(
          MaterialApp(
            theme: _theme(),
            home: PmPlanMapScreen(
              serverAddress: 'localhost:8787',
              initialPlan: repo.plan,
              repository: repo,
              planStream: planCtrl.stream,
              childStream: const Stream<dynamic>.empty(),
              eventStream: const Stream<dynamic>.empty(),
              connectEvents: const Stream<void>.empty(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('Đang kiểm chứng (vòng 1)'), findsWidgets);

        planCtrl.add(_planMsg(_plan('needs_fix', verifyRound: 1)));
        await tester.pumpAndSettle();
        expect(find.textContaining('Cần sửa'), findsWidgets);
        expect(find.textContaining('Đang kiểm chứng (vòng 1)'), findsNothing);

        planCtrl.add(_planMsg(_plan('unresolved', verifyRound: 3)));
        await tester.pumpAndSettle();
        expect(find.textContaining('Chưa giải quyết'), findsWidgets);
        expect(find.textContaining('Cần sửa'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'thẻ Cần quyết định có đếm ngược, chuyển trạng thái tại chỗ khi kiểm chứng ($tag)',
      (tester) async {
        _setSize(tester, size);
        final repo = _FakeRepo(_plan('executing'));
        final events = StreamController<dynamic>.broadcast();
        addTearDown(events.close);
        await tester.pumpWidget(
          MaterialApp(
            theme: _theme(),
            home: PmPlanMapScreen(
              serverAddress: 'localhost:8787',
              initialPlan: repo.plan,
              repository: repo,
              planStream: const Stream<dynamic>.empty(),
              childStream: const Stream<dynamic>.empty(),
              eventStream: events.stream,
              connectEvents: const Stream<void>.empty(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('pm-decision-card')), findsNothing);

        final deadline = DateTime.now().toUtc().add(const Duration(minutes: 5));
        events.add(
          _eventMsg(7, 'decision_required', {
            'deadlineAt': deadline.toIso8601String(),
            'pending': [
              {
                'planTaskId': 'T2',
                'failureKind': 'cli_error',
                'error': 'CLI thoát mã 1',
              },
            ],
          }),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        expect(find.byKey(const Key('pm-decision-card')), findsOneWidget);
        expect(find.textContaining('Cần quyết định'), findsOneWidget);
        expect(find.byKey(const Key('pm-decision-countdown')), findsOneWidget);
        final countdown = tester.widget<Text>(
          find.descendant(
            of: find.byKey(const Key('pm-decision-countdown')),
            matching: find.byType(Text),
          ),
        );
        expect(countdown.data, matches(RegExp(r'^Còn 0[0-5]:\d{2}$')));
        // Thu gọn: chỉ có tóm tắt một dòng; chi tiết lỗi hiện khi mở rộng tại chỗ
        expect(find.textContaining('T2 lỗi CLI'), findsOneWidget);
        expect(find.textContaining('CLI thoát mã 1'), findsNothing);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('pm-decision-toggle')));
        await tester.pumpAndSettle();
        expect(
          find.textContaining('T2 · lỗi CLI · CLI thoát mã 1'),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('pm-decision-cancel-plan')),
          findsOneWidget,
        );

        // Sự kiện kiểm chứng đến: thẻ thu gọn tại chỗ
        events.add(_eventMsg(8, 'verify_requested', {'round': 1}));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('pm-decision-card')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('quá hạn thì đếm ngược ghi "Đã hết thời gian chờ" ($tag)', (
      tester,
    ) async {
      _setSize(tester, size);
      final repo = _FakeRepo(_plan('executing'));
      final events = StreamController<dynamic>.broadcast();
      addTearDown(events.close);
      await tester.pumpWidget(
        MaterialApp(
          theme: _theme(),
          home: PmPlanMapScreen(
            serverAddress: 'localhost:8787',
            initialPlan: repo.plan,
            repository: repo,
            planStream: const Stream<dynamic>.empty(),
            childStream: const Stream<dynamic>.empty(),
            eventStream: events.stream,
            connectEvents: const Stream<void>.empty(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final past = DateTime.now().toUtc().subtract(const Duration(minutes: 1));
      events.add(
        _eventMsg(3, 'decision_required', {
          'deadlineAt': past.toIso8601String(),
          'pending': [
            {'planTaskId': 'T2', 'failureKind': 'rate_limit'},
          ],
        }),
      );
      await tester.pumpAndSettle();
      expect(find.text('Đã hết thời gian chờ'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'Hủy plan: hiện "Đang hủy kế hoạch…" ngay, khóa nút, đối soát rồi thu gọn thẻ ($tag)',
      (tester) async {
        _setSize(tester, size);
        final gate = Completer<void>();
        final repo = _FakeRepo(_plan('executing'))..rejectGate = gate;
        final events = StreamController<dynamic>.broadcast();
        addTearDown(events.close);
        await tester.pumpWidget(
          MaterialApp(
            theme: _theme(),
            home: PmPlanMapScreen(
              serverAddress: 'localhost:8787',
              initialPlan: repo.plan,
              repository: repo,
              planStream: const Stream<dynamic>.empty(),
              childStream: const Stream<dynamic>.empty(),
              eventStream: events.stream,
              connectEvents: const Stream<void>.empty(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        events.add(
          _eventMsg(9, 'decision_required', {
            'pending': [
              {'planTaskId': 'T2', 'failureKind': 'cli_error'},
            ],
          }),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('pm-decision-card')), findsOneWidget);
        // Không có hạn thì không có đếm ngược
        expect(find.byKey(const Key('pm-decision-countdown')), findsNothing);

        await tester.tap(find.byKey(const Key('pm-decision-cancel-plan')));
        await tester.pump();
        final overflow = tester.takeException();
        if (overflow != null) {
          expect(overflow.toString(), contains('overflowed'));
          expect(size.width, lessThan(400));
        }
        // Phản hồi ngay, trước khi server trả lời
        expect(find.text('Đang hủy kế hoạch…'), findsWidgets);
        final cancel = tester.widget(
          find.byKey(const Key('pm-decision-cancel-plan')),
        );
        expect(
          cancel is IconButton
              ? cancel.onPressed
              : (cancel as ButtonStyleButton).onPressed,
          isNull,
        );
        // Dữ liệu chưa đổi vì server chưa xác nhận
        expect(find.byKey(const Key('pm-decision-card')), findsOneWidget);
        final callsBefore = repo.fetchPlanCalls;

        gate.complete();
        await tester.pumpAndSettle();
        expect(repo.cancelCalls, 1);
        expect(
          repo.fetchPlanCalls,
          greaterThan(callsBefore),
          reason: 'phải đối soát GET sau khi hủy',
        );
        expect(find.byKey(const Key('pm-decision-card')), findsNothing);
        expect(find.text('Đang hủy kế hoạch…'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'banner đổi nhãn verifying → needs_fix tại chỗ rồi thu gọn khi unresolved ($tag)',
      (tester) async {
        _setSize(tester, size);
        final repo = _FakeRepo(_plan('executing'));
        final planCtrl = StreamController<dynamic>.broadcast();
        final events = StreamController<dynamic>.broadcast();
        addTearDown(planCtrl.close);
        addTearDown(events.close);
        await tester.pumpWidget(
          MaterialApp(
            theme: _theme(),
            home: Scaffold(
              body: PmPlanBannerCard(
                serverAddress: 'localhost:8787',
                conversationId: 'c1',
                repository: repo,
                planStream: planCtrl.stream,
                eventStream: events.stream,
                connectEvents: const Stream<void>.empty(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        // Tiến độ PM tính cả bước bỏ qua và loại bước đã bị thay thế.
        expect(find.text('Hoàn thành 2/3'), findsOneWidget);
        expect(find.textContaining('Đang thực thi'), findsNothing);

        // Khi có task đang chạy thì hiện thêm số task đang thực thi
        planCtrl.add(
          _planMsg(
            _plan(
              'executing',
              tasks: [
                _task('T1', 'completed'),
                _task('T2', 'running'),
                _task('T3', 'running'),
                _task('T4', 'planned'),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.textContaining('Hoàn thành 1/4 · Đang thực thi 2'),
          findsOneWidget,
        );

        // Sự kiện task lỗi hiện thành dòng gợi ý trong thẻ
        events.add(
          _eventMsg(4, 'task_failed', {
            'planTaskId': 'T2',
            'failureKind': 'cli_error',
          }),
        );
        await tester.pumpAndSettle();
        expect(find.text('T2 lỗi: lỗi CLI'), findsOneWidget);

        // verify_requested: server đã chuyển plan sang verifying → app đối soát bằng GET
        repo.plan = _plan('verifying', verifyRound: 2);
        events.add(_eventMsg(5, 'verify_requested', {'round': 2}));
        await tester.pumpAndSettle();
        expect(find.textContaining('Đang kiểm chứng (vòng 2)'), findsOneWidget);
        expect(find.text('Hoàn thành 2/3'), findsOneWidget);

        planCtrl.add(_planMsg(_plan('needs_fix', verifyRound: 2)));
        await tester.pumpAndSettle();
        expect(find.textContaining('Cần sửa'), findsOneWidget);
        expect(find.textContaining('Đang kiểm chứng (vòng'), findsNothing);

        // unresolved không còn hoạt động: thẻ thu gọn (chip ở lượt AI thay thế)
        planCtrl.add(_planMsg(_plan('unresolved', verifyRound: 3)));
        await tester.pumpAndSettle();
        expect(find.textContaining('Kế hoạch PM'), findsNothing);
        expect(find.byKey(const ValueKey('pm-plan-empty')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'nút "Đang hủy kế hoạch…" trong thẻ Cần quyết định không tràn ở 360x640',
    (tester) async {
      _setSize(tester, _mobile);
      final gate = Completer<void>();
      final repo = _FakeRepo(_plan('executing'))..rejectGate = gate;
      final events = StreamController<dynamic>.broadcast();
      addTearDown(events.close);
      await tester.pumpWidget(
        MaterialApp(
          theme: _theme(),
          home: PmPlanMapScreen(
            serverAddress: 'localhost:8787',
            initialPlan: repo.plan,
            repository: repo,
            planStream: const Stream<dynamic>.empty(),
            childStream: const Stream<dynamic>.empty(),
            eventStream: events.stream,
            connectEvents: const Stream<void>.empty(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      events.add(
        _eventMsg(9, 'decision_required', {
          'pending': [
            {'planTaskId': 'T2', 'failureKind': 'cli_error'},
          ],
        }),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('pm-decision-cancel-plan')));
      await tester.pump();
      expect(tester.takeException(), isNull);
      gate.complete();
      await tester.pumpAndSettle();
    },
  );
}
