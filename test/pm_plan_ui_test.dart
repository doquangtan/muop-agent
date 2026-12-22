import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/pm_plan_banner_card.dart';
import 'package:muop_agent/features/delegation/presentation/pm_plan_map_screen.dart';

class _FakePlanRepo extends DelegationRepository {
  _FakePlanRepo(this._plan);

  PmPlan _plan;
  String? approvedPlanId;
  String? rejectedPlanId;
  String? overriddenModel;

  @override
  Future<PmPlan?> fetchLatestPlan(
    String address, {
    String? parentConversationId,
    String? planId,
  }) async =>
      _plan;

  @override
  Future<List<String>> fetchAvailableModels(String address) async => const [
        'claude-cli:claude-haiku-5-5-high',
        'agy:gemini-helium-high',
      ];

  @override
  Future<({PmPlan? plan, String? error})> approvePlan(
    String address, {
    required String planId,
    bool? enableAutoApprove,
  }) async {
    approvedPlanId = planId;
    _plan = PmPlan(
      planId: _plan.planId,
      rootConversationId: _plan.rootConversationId,
      parentConversationId: _plan.parentConversationId,
      projectPath: _plan.projectPath,
      goal: _plan.goal,
      status: 'executing',
      verificationSteps: _plan.verificationSteps,
      tasks: [
        for (final t in _plan.tasks)
          PmPlanTask(
            id: t.id,
            title: t.title,
            role: t.role,
            prompt: t.prompt,
            status: t.dependsOn.isEmpty ? 'running' : 'planned',
            assignedModel: t.assignedModel,
            priorityRank: t.priorityRank,
            wave: t.wave,
            scopeFiles: t.scopeFiles,
            dependsOn: t.dependsOn,
            acceptanceCriteria: t.acceptanceCriteria,
            estimatedComplexity: t.estimatedComplexity,
          ),
      ],
    );
    return (plan: _plan, error: null);
  }

  @override
  Future<({PmPlan? plan, String? error})> rejectPlan(
    String address, {
    required String planId,
    String reason = '',
  }) async {
    rejectedPlanId = planId;
    _plan = PmPlan(
      planId: _plan.planId,
      rootConversationId: _plan.rootConversationId,
      parentConversationId: _plan.parentConversationId,
      projectPath: _plan.projectPath,
      goal: _plan.goal,
      status: 'rejected',
      tasks: _plan.tasks,
    );
    return (plan: _plan, error: null);
  }

  @override
  Future<({PmPlan? plan, String? error})> overridePlanTaskModel(
    String address, {
    required String planId,
    required String planTaskId,
    required String model,
  }) async {
    overriddenModel = model;
    _plan = PmPlan(
      planId: _plan.planId,
      rootConversationId: _plan.rootConversationId,
      parentConversationId: _plan.parentConversationId,
      projectPath: _plan.projectPath,
      goal: _plan.goal,
      status: _plan.status,
      verificationSteps: _plan.verificationSteps,
      tasks: [
        for (final t in _plan.tasks)
          if (t.id == planTaskId)
            PmPlanTask(
              id: t.id,
              title: t.title,
              role: t.role,
              prompt: t.prompt,
              status: t.status,
              assignedModel: model,
              priorityRank: t.priorityRank,
              wave: t.wave,
              scopeFiles: t.scopeFiles,
              dependsOn: t.dependsOn,
              acceptanceCriteria: t.acceptanceCriteria,
              estimatedComplexity: t.estimatedComplexity,
            )
          else
            t,
      ],
    );
    return (plan: _plan, error: null);
  }
}

PmPlan _samplePlan() => const PmPlan(
      planId: 'plan-1',
      rootConversationId: 'conv-1',
      parentConversationId: 'conv-1',
      projectPath: '/tmp/pm-demo',
      goal: 'Xây dựng ứng dụng TODO tối giản',
      status: 'pending_approval',
      verificationSteps: ['python3 test_calc.py'],
      tasks: [
        PmPlanTask(
          id: 'T1',
          title: 'Tạo backend API',
          role: 'backend',
          prompt: 'Viết calc.py',
          status: 'planned',
          assignedModel: 'claude-cli:claude-haiku-5-5-high',
          priorityRank: 2,
          wave: 0,
          scopeFiles: ['calc.py'],
          acceptanceCriteria: ['add(2,3) == 5'],
          estimatedComplexity: 'small',
        ),
        PmPlanTask(
          id: 'T2',
          title: 'Tạo giao diện web',
          role: 'frontend',
          prompt: 'Viết index.html',
          status: 'planned',
          assignedModel: 'agy:gemini-helium-high',
          priorityRank: 1,
          wave: 0,
          scopeFiles: ['index.html'],
          acceptanceCriteria: ['Có h1'],
          estimatedComplexity: 'small',
        ),
        PmPlanTask(
          id: 'T3',
          title: 'Viết kiểm thử tích hợp',
          role: 'test',
          prompt: 'Kiểm thử cả 2',
          status: 'planned',
          assignedModel: 'claude-cli:claude-haiku-5-5-high',
          priorityRank: 2,
          wave: 1,
          dependsOn: ['T1', 'T2'],
          scopeFiles: ['test_all.py'],
          acceptanceCriteria: ['Pass 100%'],
          estimatedComplexity: 'medium',
        ),
      ],
    );

void main() {
  testWidgets('PmPlanBannerCard hiện kế hoạch chờ duyệt, mở map và duyệt chạy', (
    tester,
  ) async {
    final repo = _FakePlanRepo(_samplePlan());
    final ctrl = StreamController<dynamic>.broadcast();
    addTearDown(ctrl.close);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: PmPlanBannerCard(
            serverAddress: 'localhost:8787',
            conversationId: 'conv-1',
            repository: repo,
            planStream: ctrl.stream,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('Kế hoạch PM · 3 việc con'), findsOneWidget);
    expect(find.text('Duyệt & Chạy'), findsOneWidget);

    await tester.tap(find.byKey(const Key('pm-plan-approve-btn')));
    await tester.pumpAndSettle();

    expect(repo.approvedPlanId, 'plan-1');
    expect(find.textContaining('Đang thực thi'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('PmPlanMapScreen vẽ đủ 3 node DAG, mở chi tiết và duyệt', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final repo = _FakePlanRepo(_samplePlan());
    final ctrl = StreamController<dynamic>.broadcast();
    addTearDown(ctrl.close);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: PmPlanMapScreen(
          serverAddress: 'localhost:8787',
          initialPlan: _samplePlan(),
          repository: repo,
          planStream: ctrl.stream,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('MỤC TIÊU CHÍNH'), findsOneWidget);
    expect(find.text('KIỂM CHỨNG PM'), findsOneWidget);
    expect(find.byKey(const ValueKey('pm-plan-node-T1')), findsOneWidget);
    expect(find.byKey(const ValueKey('pm-plan-node-T2')), findsOneWidget);
    expect(find.byKey(const ValueKey('pm-plan-node-T3')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('pm-plan-node-T1')));
    await tester.pumpAndSettle();
    expect(find.text('Tiêu chí nghiệm thu'), findsOneWidget);
    expect(find.text('✓ add(2,3) == 5'), findsOneWidget);

    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('pm-plan-map-approve')));
    await tester.pumpAndSettle();
    expect(repo.approvedPlanId, 'plan-1');
    expect(tester.takeException(), isNull);
  });
}
