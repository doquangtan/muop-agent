import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/coordinator_switch_sheet.dart';
import 'package:muop_agent/features/delegation/presentation/pm_plan_banner_card.dart';
import 'package:muop_agent/features/delegation/presentation/pm_plan_map_screen.dart';

const _desktop = Size(1280, 800);
const _mobile = Size(360, 640);

const _fullMeta = DelegationModelMeta(
  models: [
    'claude-cli:claude-sonnet-5-5-low',
    'claude-cli:claude-sonnet-5-5-medium',
    'claude-cli:claude-sonnet-5-5-high',
    'agy:gemini-4-hydrogen-low',
    'agy:gemini-4-hydrogen-medium',
    'agy:gemini-4-hydrogen-high',
    'agy:gemini-4-pro-low',
    'agy:gemini-4-pro-high',
    'codex:gpt-5.4-low',
    'codex:gpt-5.4-medium',
    'codex:gpt-5.4-high',
  ],
  labels: {
    'claude-cli:claude-sonnet-5-5-low': 'Claude Sonnet 5.5 (Low)',
    'claude-cli:claude-sonnet-5-5-medium': 'Claude Sonnet 5.5 (Medium)',
    'claude-cli:claude-sonnet-5-5-high': 'Claude Sonnet 5.5 (High)',
    'agy:gemini-4-hydrogen-low': 'Gemini Hydrogen (Low)',
    'agy:gemini-4-hydrogen-medium': 'Gemini Hydrogen (Medium)',
    'agy:gemini-4-hydrogen-high': 'Gemini Hydrogen (High)',
    'agy:gemini-4-pro-low': 'Gemini Pro (Low)',
    'agy:gemini-4-pro-high': 'Gemini Pro (High)',
    'codex:gpt-5.4-low': 'GPT-5.4 (Low)',
    'codex:gpt-5.4-medium': 'GPT-5.4 (Medium)',
    'codex:gpt-5.4-high': 'GPT-5.4 (High)',
  },
  effortLevels: ['low', 'medium', 'high', 'xhigh', 'max'],
);

PmPlan _makePlan(String status) => PmPlan(
  planId: 'plan-1',
  rootConversationId: 'conv-1',
  parentConversationId: 'conv-1',
  projectPath: '/tmp/demo',
  goal: 'Hoàn thiện tính năng đổi điều phối viên',
  status: status,
  tasks: const [
    PmPlanTask(
      id: 'T1',
      title: 'Cập nhật UI',
      role: 'frontend',
      prompt: 'Làm UI',
      status: 'running',
      assignedModel: 'claude-cli:claude-sonnet-5-5-medium',
    ),
    PmPlanTask(
      id: 'T2',
      title: 'Viết test',
      role: 'qa',
      prompt: 'Test',
      status: 'completed',
      assignedModel: 'agy:gemini-4-hydrogen-low',
    ),
  ],
);

PmModeStatus _makePmMode() => const PmModeStatus(
  conversationId: 'conv-1',
  rootConversationId: 'conv-1',
  enabled: true,
  featureEnabled: true,
  configuredModelCount: 3,
  depth: 0,
  maxDepth: 2,
  usedSubagents: 1,
  maxSubagents: 6,
  remainingSubagents: 5,
  runningSubagents: 1,
  maxConcurrentTotal: 2,
);

class _SwitchCall {
  _SwitchCall({
    required this.conversationId,
    required this.model,
    required this.reason,
    required this.clientMessageId,
  });

  final String conversationId;
  final String model;
  final String? reason;
  final String? clientMessageId;
}

class _FakeDelegationRepo extends DelegationRepository {
  _FakeDelegationRepo({
    this.meta = _fullMeta,
    PmPlan? plan,
  }) : plan = plan ?? _makePlan('executing');

  DelegationModelMeta meta;
  PmPlan plan;
  PmModeStatus pmMode = _makePmMode();

  Completer<CoordinatorSwitchResult>? switchGate;
  CoordinatorSwitchResult? nextResult;
  final List<_SwitchCall> switchCalls = [];
  int fetchPlanCalls = 0;
  int fetchPmModeCalls = 0;
  int fetchMetaCalls = 0;

  @override
  Future<DelegationModelMeta> fetchModelMeta(String address) async {
    fetchMetaCalls++;
    return meta;
  }

  @override
  Future<List<String>> fetchAvailableModels(String address) async => meta.models;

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
  Future<PmModeStatus?> fetchPmMode(
    String address,
    String conversationId,
  ) async {
    fetchPmModeCalls++;
    return pmMode;
  }

  @override
  Future<PmEventsResponse> fetchEvents(
    String address, {
    required String parentConversationId,
  }) async => const PmEventsResponse(ok: true);

  @override
  Future<CoordinatorSwitchResult> switchCoordinator(
    String address, {
    required String conversationId,
    required String model,
    String? reason,
    String? clientMessageId,
  }) async {
    switchCalls.add(
      _SwitchCall(
        conversationId: conversationId,
        model: model,
        reason: reason,
        clientMessageId: clientMessageId,
      ),
    );
    final gate = switchGate;
    if (gate != null) return gate.future;
    return nextResult ??
        CoordinatorSwitchResult(
          ok: true,
          conversationId: conversationId,
          model: model,
          plan: plan,
          stopped: true,
        );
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
  testWidgets(
    'nút Đổi điều phối viên trên banner và sơ đồ chỉ hiện khi plan active và không phải máy phụ',
    (tester) async {
      _setSize(tester, _desktop);
      final planCtrl = StreamController<dynamic>.broadcast();
      final eventCtrl = StreamController<dynamic>.broadcast();
      final connectCtrl = StreamController<void>.broadcast();
      addTearDown(planCtrl.close);
      addTearDown(eventCtrl.close);
      addTearDown(connectCtrl.close);
      final repo = _FakeDelegationRepo();

      // Banner khi active + không phải máy phụ → hiện nút
      await tester.pumpWidget(
        MaterialApp(
          theme: _theme(),
          home: Scaffold(
            body: PmPlanBannerCard(
              serverAddress: 'http://127.0.0.1:8787',
              conversationId: 'conv-1',
              initialPlan: _makePlan('executing'),
              repository: repo,
              planStream: planCtrl.stream,
              eventStream: eventCtrl.stream,
              connectEvents: connectCtrl.stream,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('pm-plan-switch-coordinator-btn')), findsOneWidget);
      expect(find.byTooltip('Đổi điều phối viên'), findsOneWidget);

      // Banner khi isPeerSession == true → ẩn nút
      await tester.pumpWidget(
        MaterialApp(
          theme: _theme(),
          home: Scaffold(
            body: PmPlanBannerCard(
              serverAddress: 'http://127.0.0.1:8787',
              conversationId: 'conv-1',
              initialPlan: _makePlan('executing'),
              repository: repo,
              planStream: planCtrl.stream,
              eventStream: eventCtrl.stream,
              connectEvents: connectCtrl.stream,
              isPeerSession: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('pm-plan-switch-coordinator-btn')), findsNothing);

      // Sơ đồ khi active → hiện nút; khi completed → ẩn nút; khi máy phụ → ẩn nút
      for (final c in [
        (status: 'executing', peer: false, visible: true),
        (status: 'completed', peer: false, visible: false),
        (status: 'cancelled', peer: false, visible: false),
        (status: 'unresolved', peer: false, visible: false),
        (status: 'executing', peer: true, visible: false),
      ]) {
        repo.plan = _makePlan(c.status);
        await tester.pumpWidget(
          MaterialApp(
            theme: _theme(),
            home: PmPlanMapScreen(
              key: ValueKey('map-${c.status}-${c.peer}'),
              serverAddress: 'http://127.0.0.1:8787',
              initialPlan: _makePlan(c.status),
              repository: repo,
              planStream: planCtrl.stream,
              childStream: const Stream.empty(),
              eventStream: eventCtrl.stream,
              connectEvents: connectCtrl.stream,
              isPeerSession: c.peer,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('pm-plan-map-switch-coordinator')),
          c.visible ? findsOneWidget : findsNothing,
          reason: 'status=${c.status}, peer=${c.peer}',
        );
      }
    },
  );

  for (final size in [_desktop, _mobile]) {
    final tag = size == _mobile ? '360x640' : 'desktop';

    testWidgets(
      'chọn CLI → model → mức suy nghĩ, bận ngay, thành công gọi API đúng body và đối soát ($tag)',
      (tester) async {
        _setSize(tester, size);
        final repo = _FakeDelegationRepo();
        final gate = Completer<CoordinatorSwitchResult>();
        repo.switchGate = gate;

        String? switchedModel;
        PmPlan? switchedPlan;
        PmModeStatus? switchedMode;
        CoordinatorSwitchResult? popped;

        await tester.pumpWidget(
          MaterialApp(
            theme: _theme(),
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    key: const Key('open-sheet'),
                    onPressed: () async {
                      popped = await showCoordinatorSwitchSheet(
                        context,
                        serverAddress: 'http://127.0.0.1:8787',
                        conversationId: 'conv-1',
                        currentModel: 'claude-cli:claude-sonnet-5-5-high',
                        repository: repo,
                        onSwitched: (model, plan, mode) {
                          switchedModel = model;
                          switchedPlan = plan;
                          switchedMode = mode;
                        },
                      );
                    },
                    child: const Text('Mở'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.byKey(const Key('open-sheet')));
        await tester.pumpAndSettle();

        // Hiện model hiện tại và lý do mặc định
        expect(find.textContaining('Claude Sonnet 5.5 (High)'), findsOneWidget);
        final initialReasonField = tester.widget<TextField>(
          find.byKey(const Key('coordinator-reason-input')),
        );
        expect(
          initialReasonField.controller?.text,
          kDefaultCoordinatorSwitchReason,
        );

        // Chuyển sang Agy -> giữ mức hiện tại là High
        await tester.tap(find.byKey(const Key('coordinator-cli-agy')));
        await tester.pumpAndSettle();

        // Đổi model sang Gemini Pro (chỉ có low/high) -> vẫn giữ high
        await tester.tap(
          find.byKey(const ValueKey('coordinator-model-dropdown-agy')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Gemini Pro').last);
        await tester.pumpAndSettle();

        // Chọn mức Low
        final lowChip = find.byKey(
          const ValueKey('coordinator-option-agy:gemini-4-pro-low'),
        );
        await tester.ensureVisible(lowChip);
        await tester.tap(lowChip);
        await tester.pumpAndSettle();

        // Đổi sang Codex (GPT-5.4 có low/medium/high) -> giữ Low, rồi chọn Medium
        final codexChip = find.byKey(const Key('coordinator-cli-codex'));
        await tester.ensureVisible(codexChip);
        await tester.tap(codexChip);
        await tester.pumpAndSettle();
        final mediumChip = find.byKey(
          const ValueKey('coordinator-option-codex:gpt-5.4-medium'),
        );
        await tester.ensureVisible(mediumChip);
        await tester.tap(mediumChip);
        await tester.pumpAndSettle();

        // Sửa lý do
        final reasonField = find.byKey(const Key('coordinator-reason-input'));
        await tester.ensureVisible(reasonField);
        await tester.enterText(reasonField, 'Claude hết quota 5 giờ');
        await tester.pumpAndSettle();

        // Bấm Chuyển điều phối -> hiện trạng thái bận ngay, chưa đóng bảng
        final submitBtn = find.byKey(const Key('coordinator-switch-submit'));
        await tester.ensureVisible(submitBtn);
        await tester.tap(submitBtn);
        await tester.pump();

        expect(
          find.text('Đang dừng điều phối viên cũ và chuyển ngữ cảnh…'),
          findsOneWidget,
        );
        expect(find.byKey(const Key('coordinator-switch-sheet')), findsOneWidget);
        expect(find.byKey(const Key('coordinator-switch-busy')), findsOneWidget);
        // Ngay cả trong 200ms fade-out, con cũ đã nằm trong IgnorePointer nên bấm đúp không gửi lần hai.
        final fadingSubmit = find.byKey(const Key('coordinator-switch-submit'));
        if (fadingSubmit.evaluate().isNotEmpty) {
          await tester.tap(fadingSubmit, warnIfMissed: false);
          await tester.pump();
        }
        expect(repo.switchCalls, hasLength(1));
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.byKey(const Key('coordinator-switch-submit')), findsNothing);
        expect(repo.switchCalls, hasLength(1));
        final call = repo.switchCalls.single;
        expect(call.conversationId, 'conv-1');
        expect(call.model, 'codex:gpt-5.4-medium');
        expect(call.reason, 'Claude hết quota 5 giờ');
        expect(call.clientMessageId, isNotEmpty);

        // Chưa xác nhận -> chưa gọi onSwitched và chưa pop
        expect(switchedModel, isNull);
        expect(popped, isNull);

        // Máy chủ xác nhận
        gate.complete(
          CoordinatorSwitchResult(
            ok: true,
            conversationId: 'conv-1',
            model: 'codex:gpt-5.4-medium',
            plan: repo.plan,
            stopped: true,
          ),
        );
        await tester.pumpAndSettle();

        // Đã đối soát GET plan + pm-mode, gọi onSwitched và đóng sheet
        expect(repo.fetchPlanCalls, 1);
        expect(repo.fetchPmModeCalls, 1);
        expect(switchedModel, 'codex:gpt-5.4-medium');
        expect(switchedPlan, isNotNull);
        expect(switchedMode, isNotNull);
        expect(popped?.ok, isTrue);
        expect(popped?.model, 'codex:gpt-5.4-medium');
        expect(find.byKey(const Key('coordinator-switch-sheet')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'lỗi từ máy chủ giữ bảng mở, báo lỗi tiếng Việt, tắt bận và đối soát ($tag)',
      (tester) async {
        _setSize(tester, size);
        final repo = _FakeDelegationRepo();
        repo.nextResult = const CoordinatorSwitchResult(
          ok: false,
          error: 'Điều phối viên cũ chưa dừng.',
        );

        String? switchedModel;
        PmPlan? reconciledPlan;
        PmModeStatus? reconciledMode;

        await tester.pumpWidget(
          MaterialApp(
            theme: _theme(),
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    key: const Key('open-sheet'),
                    onPressed: () => showCoordinatorSwitchSheet(
                      context,
                      serverAddress: 'http://127.0.0.1:8787',
                      conversationId: 'conv-1',
                      currentModel: 'agy:gemini-4-hydrogen-low',
                      repository: repo,
                      onSwitched: (m, _, _) => switchedModel = m,
                      onReconciled: (p, pm) {
                        reconciledPlan = p;
                        reconciledMode = pm;
                      },
                    ),
                    child: const Text('Mở'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.byKey(const Key('open-sheet')));
        await tester.pumpAndSettle();

        final submitBtn = find.byKey(const Key('coordinator-switch-submit'));
        await tester.ensureVisible(submitBtn);
        await tester.tap(submitBtn);
        await tester.pumpAndSettle();

        // Giữ bảng mở, báo lỗi tiếng Việt, tắt bận (nút xuất hiện lại), đã đối soát
        expect(find.byKey(const Key('coordinator-switch-sheet')), findsOneWidget);
        expect(find.byKey(const Key('coordinator-switch-error')), findsOneWidget);
        expect(find.text('Điều phối viên cũ chưa dừng.'), findsOneWidget);
        expect(find.byKey(const Key('coordinator-switch-submit')), findsOneWidget);
        expect(switchedModel, isNull);
        expect(repo.fetchPlanCalls, 1);
        expect(repo.fetchPmModeCalls, 1);
        expect(reconciledPlan, isNotNull);
        expect(reconciledMode, isNotNull);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'banner và sơ đồ hiển thị không tràn ở $tag',
      (tester) async {
        _setSize(tester, size);
        final repo = _FakeDelegationRepo();
        final planCtrl = StreamController<dynamic>.broadcast();
        final eventCtrl = StreamController<dynamic>.broadcast();
        final connectCtrl = StreamController<void>.broadcast();
        addTearDown(planCtrl.close);
        addTearDown(eventCtrl.close);
        addTearDown(connectCtrl.close);

        await tester.pumpWidget(
          MaterialApp(
            theme: _theme(),
            home: Scaffold(
              body: PmPlanBannerCard(
                serverAddress: 'http://127.0.0.1:8787',
                conversationId: 'conv-1',
                initialPlan: _makePlan('executing'),
                repository: repo,
                planStream: planCtrl.stream,
                eventStream: eventCtrl.stream,
                connectEvents: connectCtrl.stream,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(
          MaterialApp(
            theme: _theme(),
            home: PmPlanMapScreen(
              serverAddress: 'http://127.0.0.1:8787',
              initialPlan: _makePlan('executing'),
              repository: repo,
              planStream: planCtrl.stream,
              childStream: const Stream.empty(),
              eventStream: eventCtrl.stream,
              connectEvents: connectCtrl.stream,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'CLI không có model bị mờ kèm lý do chưa đăng nhập và mặc định effort là medium khi model hiện tại không có mức',
    (tester) async {
      _setSize(tester, _mobile);
      const partialMeta = DelegationModelMeta(
        models: [
          'claude-cli:claude-sonnet-5-5-low',
          'claude-cli:claude-sonnet-5-5-medium',
          'claude-cli:claude-sonnet-5-5-high',
        ],
        labels: {
          'claude-cli:claude-sonnet-5-5-low': 'Claude Sonnet 5.5 (Low)',
          'claude-cli:claude-sonnet-5-5-medium': 'Claude Sonnet 5.5 (Medium)',
          'claude-cli:claude-sonnet-5-5-high': 'Claude Sonnet 5.5 (High)',
        },
        effortLevels: ['low', 'medium', 'high'],
      );
      final repo = _FakeDelegationRepo(meta: partialMeta);

      await tester.pumpWidget(
        MaterialApp(
          theme: _theme(),
          home: Scaffold(
            body: CoordinatorSwitchSheet(
              serverAddress: 'http://127.0.0.1:8787',
              conversationId: 'conv-1',
              currentModel: 'agy:legacy-model',
              repository: repo,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Agy và Codex bị mờ kèm lý do chưa đăng nhập
      expect(find.text('Agy · chưa đăng nhập'), findsOneWidget);
      expect(find.text('Codex · chưa đăng nhập'), findsOneWidget);
      final agyChip = tester.widget<ChoiceChip>(
        find.byKey(const Key('coordinator-cli-agy')),
      );
      final codexChip = tester.widget<ChoiceChip>(
        find.byKey(const Key('coordinator-cli-codex')),
      );
      expect(agyChip.onSelected, isNull);
      expect(codexChip.onSelected, isNull);

      // Mặc định chọn medium khi currentModel không có effort
      final medChip = tester.widget<ChoiceChip>(
        find.byKey(
          const ValueKey('coordinator-option-claude-cli:claude-sonnet-5-5-medium'),
        ),
      );
      expect(medChip.selected, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('PmEventRow hiển thị coordinator_changed đúng nhãn tiếng Việt', (
    tester,
  ) async {
    _setSize(tester, _mobile);
    const event = PmEvent(
      seq: 42,
      parentConversationId: 'conv-1',
      planId: 'plan-1',
      kind: 'coordinator_changed',
      createdAt: '2026-12-23T12:00:00Z',
      payload: {
        'from': 'claude-cli:claude-sonnet-5-5-high',
        'to': 'codex:gpt-5.4-medium',
        'reason': 'hết quota',
      },
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: _theme(),
        home: const Scaffold(
          body: Padding(
            padding: EdgeInsets.all(12),
            child: PmEventRow(event: event),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text('Đổi điều phối viên: claude-sonnet-5-5-high → GPT 5.4 (Medium)'),
      findsOneWidget,
    );

    // Mở chi tiết
    await tester.tap(find.byKey(const ValueKey('pm-event-toggle-42')));
    await tester.pumpAndSettle();
    expect(find.textContaining('hết quota'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
