import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/ai_brand.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/ai_brand_icon.dart';
import 'package:muop_agent/features/agent_map/domain/turn_lanes.dart'
    as turn_lanes;
import 'package:muop_agent/features/chat/domain/model_groups.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/coordinator_switch_sheet.dart';
import 'package:muop_agent/features/delegation/presentation/delegation_model_picker.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/domain/office_scene.dart';
import 'package:muop_agent/features/office_map/presentation/office_actor_sprite.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/subagents/domain/subagent_model_parser.dart';

const _opencodeModels = [
  'opencode:muse/muse-glimmer-1.5',
  'opencode:opencode/deepseek-v4.1-flash-free#low',
  'opencode:opencode/deepseek-v4.1-flash-free#high',
  'claude-cli:claude-sonnet-5-5-medium',
  'agy:gemini-4-argon-medium',
  'codex:gpt-6-sol-high',
];

const _opencodeLabels = {
  'opencode:opencode/deepseek-v4.1-flash-free#low':
      'DeepSeek V4.1 Flash Free#low',
  'opencode:opencode/deepseek-v4.1-flash-free#high':
      'DeepSeek V4.1 Flash Free#high',
  'opencode:muse/muse-glimmer-1.5': 'Muse Glimmer 1.5',
  'claude-cli:claude-sonnet-5-5-medium': 'Claude Sonnet 5.5 (Medium)',
  'agy:gemini-4-argon-medium': 'Gemini 4 Argon (Medium)',
  'codex:gpt-6-sol-high': 'GPT-6 Sol (High)',
};

void main() {
  group('AiBrand với opencode', () {
    test('ofModel và ofProviderKey trả null cho opencode (không nhận nhầm hãng khác)', () {
      expect(
        AiBrand.ofModel('opencode:opencode/deepseek-v4.1-flash-free#low'),
        isNull,
      );
      expect(AiBrand.ofModel('opencode:anthropic/claude-opus-4'), isNull);
      expect(AiBrand.ofModel('opencode:openai/gpt-5#high'), isNull);
      expect(AiBrand.ofModel('opencode:google/gemini-2.5-pro'), isNull);
      expect(AiBrand.ofProviderKey('opencode'), isNull);
      expect(AiBrand.ofProviderKey('OpenCode'), isNull);
      // 3 hãng CLI cũ không đổi
      expect(AiBrand.ofModel('claude-cli:claude-opus-4-6-high'), AiBrand.claude);
      expect(AiBrand.ofModel('codex:gpt-6-sol-high'), AiBrand.codex);
      expect(AiBrand.ofModel('agy:gemini-4-neon-high'), AiBrand.antigravity);
    });
  });

  group('Quota với opencode', () {
    test('quotaScopeFromModel trả opencode, không rơi về agy', () {
      expect(
        quotaScopeFromModel('opencode:opencode/deepseek-v4.1-flash-free#low'),
        kOpencodeProvider,
      );
      expect(
        quotaScopeFromModel('opencode:anthropic/claude-sonnet-4#high'),
        kOpencodeProvider,
      );
      expect(
        resolveQuotaTarget(
          selectedModel: 'opencode:muse/muse-glimmer-1.5',
        ).scope,
        kOpencodeProvider,
      );
    });

    test('QuotaReport.providerLabel hiển thị opencode', () {
      expect(QuotaReport.missing(kOpencodeProvider).providerLabel, 'opencode');
      expect(QuotaReport.missing('claude').providerLabel, 'Claude Code CLI');
      expect(QuotaReport.missing('codex').providerLabel, 'OpenAI Codex');
      expect(QuotaReport.missing('agy').providerLabel, 'Antigravity (agy)');
    });
  });

  group('parseSubagentModelInfo với opencode', () {
    test('tách đúng provider, tên model gọn và variant sau #', () {
      final info = parseSubagentModelInfo(
        rawModel: 'opencode:opencode/deepseek-v4.1-flash-free#low',
      );
      expect(info.providerKey, kOpencodeProvider);
      expect(info.providerLabel, 'opencode');
      expect(info.modelName, 'Deepseek V4.1 Flash Free');
      expect(info.effortKey, 'low');
      expect(info.effortLabel, 'Thấp (Low)');
      expect(info.accountId, isNull);
    });

    test('model opencode không có variant hoặc có / trong modelID', () {
      final noVar = parseSubagentModelInfo(
        rawModel: 'opencode:muse/muse-glimmer-1.5',
      );
      expect(noVar.providerKey, kOpencodeProvider);
      expect(noVar.providerLabel, 'opencode');
      expect(noVar.hasEffort, isFalse);
      expect(noVar.accountId, isNull);

      final nested = parseSubagentModelInfo(
        rawModel: 'opencode:foo/a/b@rev#high',
      );
      expect(nested.providerKey, kOpencodeProvider);
      expect(nested.effortKey, 'high');
      expect(nested.accountId, isNull);
    });

    test('fallbackProvider opencode với model không có tiền tố opencode:', () {
      final info = parseSubagentModelInfo(
        rawModel: 'opencode/deepseek-v4.1-flash-free',
        fallbackProvider: 'opencode',
      );
      expect(info.providerKey, kOpencodeProvider);
      expect(info.providerLabel, 'opencode');
      expect(info.modelName, 'Deepseek V4.1 Flash Free');
    });
  });

  group('Delegation domain & repository với opencode', () {
    test('delegationModelsFromMeta giữ đủ 4 provider và bỏ model lạ', () {
      final models = delegationModelsFromMeta([
        'claude-cli:claude-haiku-5-5-high',
        'agy:gemini-helium-high',
        'codex:gpt-6.3-astra-high',
        'opencode:opencode/deepseek-v4.1-flash-free#low',
        'unknown:model',
      ]);
      expect(models, [
        'claude-cli:claude-haiku-5-5-high',
        'agy:gemini-helium-high',
        'codex:gpt-6.3-astra-high',
        'opencode:opencode/deepseek-v4.1-flash-free#low',
      ]);
    });

    test('pmProviderLabel và shortPmModelName nhận đúng opencode', () {
      expect(
        pmProviderLabel('opencode:opencode/deepseek-v4.1-flash-free#low'),
        'opencode',
      );
      expect(pmProviderLabel('opencode:muse/muse-glimmer-1.5'), 'opencode');
      expect(pmProviderLabel('claude-cli:claude-opus-4-6-high'), 'Claude');
      expect(pmProviderLabel('codex:gpt-6-sol-high'), 'Codex');
      expect(pmProviderLabel('agy:gemini-4-argon-high'), 'agy');

      final rule = const DelegationModelRule(
        model: 'opencode:opencode/deepseek-v4.1-flash-free#low',
      );
      expect(rule.providerLabel, 'opencode');
      expect(
        shortPmModelName('opencode:opencode/deepseek-v4.1-flash-free#low'),
        'Deepseek V4.1 Flash Free (Low)',
      );
    });
  });

  group('office_map & agent_map với opencode', () {
    test('deriveOfficeScene gán provider opencode cho manager và task worker', () {
      final plan = PmPlan(
        planId: 'p-oc',
        rootConversationId: 'c-1',
        parentConversationId: 'c-1',
        projectPath: '/tmp/proj',
        goal: 'Test opencode',
        status: 'executing',
        tasks: [
          const PmPlanTask(
            id: 'T1',
            title: 'Code opencode',
            role: 'frontend',
            prompt: 'Do work',
            status: 'running',
            assignedModel: 'opencode:opencode/deepseek-v4.1-flash-free#low',
          ),
        ],
      );
      final scene = deriveOfficeScene(
        plan,
        const [],
        coordinatorModel: 'opencode:muse/muse-glimmer-1.5',
      );
      final manager = scene.actors.firstWhere((a) => a.rank == OfficeRank.manager);
      final worker = scene.actors.firstWhere((a) => a.taskId == 'T1');
      expect(manager.provider, 'opencode');
      expect(worker.provider, 'opencode');
    });

    test('turn_lanes nhận diện provider opencode và codex đúng', () {
      expect(
        turn_lanes.providerOfModel(
          'opencode:opencode/deepseek-v4.1-flash-free#low',
        ),
        'opencode',
      );
      expect(turn_lanes.providerOfModel('opencode:anthropic/claude-opus-4'), 'opencode');
      expect(turn_lanes.providerOfModel('codex:gpt-6-sol-high'), 'codex');
      expect(turn_lanes.providerOfSource('opencode'), 'opencode');
      expect(turn_lanes.providerOfSource('codex'), 'codex');
      expect(turn_lanes.providerOfSource('claude-cli'), 'claude');
      expect(turn_lanes.providerOfSource('agy'), 'agy');

      final t0 = DateTime.utc(2027, 1, 1, 10, 0);
      final t1 = DateTime.utc(2027, 1, 1, 10, 5);
      final span = turn_lanes.TurnSpan(
        stepIndices: const {},
        start: t0,
        end: t1,
        provider: 'opencode',
      );
      final lanes = [
        SubagentLane(
          id: 'oc-sub',
          name: 'OC Sub',
          role: '',
          targetRepo: '',
          status: AgentStatus.completed,
          currentPhase: AgentWorkflowPhase.contractDiscovery,
          currentStepIndex: 0,
          currentActionText: '',
          currentToolName: '',
          promptBrief: '',
          steps: const [],
          progress: 1,
          filesModified: const [],
          parentId: 'Coordinator',
          spawned: true,
          spawnedAt: t0.add(const Duration(minutes: 1)),
          memberSource: 'opencode',
        ),
        SubagentLane(
          id: 'agy-sub',
          name: 'Agy Sub',
          role: '',
          targetRepo: '',
          status: AgentStatus.completed,
          currentPhase: AgentWorkflowPhase.contractDiscovery,
          currentStepIndex: 0,
          currentActionText: '',
          currentToolName: '',
          promptBrief: '',
          steps: const [],
          progress: 1,
          filesModified: const [],
          parentId: 'Coordinator',
          spawned: true,
          spawnedAt: t0.add(const Duration(minutes: 2)),
          memberSource: 'agy',
        ),
      ];
      expect(
        turn_lanes.lanesForTurn(lanes, span).map((l) => l.id),
        ['oc-sub'],
      );
    });

    testWidgets('OfficeActorSprite vẽ actor opencode không lỗi và có semantics', (
      tester,
    ) async {
      final actor = const OfficeActor(
        id: 'task:T1',
        rank: OfficeRank.staff,
        taskId: 'T1',
        title: 'Task OC',
        role: 'frontend',
        model: 'opencode:opencode/deepseek-v4.1-flash-free#low',
        provider: 'opencode',
        zone: OfficeZone.codingFloor,
        activity: OfficeActivity.working,
        tone: OfficeTone.on,
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(
            seedColor: const Color(0xFF4C8DFF),
            brightness: Brightness.dark,
          ),
          home: Scaffold(body: Center(child: OfficeActorSprite(actor: actor))),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(
        find.bySemanticsLabel(RegExp('opencode')),
        findsOneWidget,
      );
    });
  });

  group('Delegation UI với opencode', () {
    testWidgets('DelegationModelPickerSheet chọn được model opencode và variant', (
      tester,
    ) async {
      String? picked;
      tester.view.physicalSize = const Size(900, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(
            seedColor: const Color(0xFF4C8DFF),
            brightness: Brightness.dark,
          ),
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  key: const ValueKey('open-picker'),
                  onPressed: () async {
                    picked = await showDelegationModelPicker(
                      context,
                      models: _opencodeModels,
                      labels: _opencodeLabels,
                      effortLevels: const ['low', 'medium', 'high'],
                      existing: const {},
                    );
                  },
                  child: const Text('Mở'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('open-picker')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('picker-cli-opencode')), findsOneWidget);
      expect(find.byType(OpencodeBrandIcon), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('picker-cli-opencode')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(
          const ValueKey(
            'picker-option-opencode:opencode/deepseek-v4.1-flash-free#high',
          ),
        ),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(
          const ValueKey(
            'picker-option-opencode:opencode/deepseek-v4.1-flash-free#high',
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('picker-confirm-btn')));
      await tester.pumpAndSettle();

      expect(picked, 'opencode:opencode/deepseek-v4.1-flash-free#high');
      expect(tester.takeException(), isNull);
    });

    testWidgets('CoordinatorSwitchSheet hiện chip opencode và trạng thái chưa đăng nhập khi rỗng', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(900, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(
            seedColor: const Color(0xFF4C8DFF),
            brightness: Brightness.dark,
          ),
          home: const Scaffold(
            body: CoordinatorSwitchSheet(
              serverAddress: 'http://127.0.0.1:0',
              conversationId: 'c-1',
              initialMeta: DelegationModelMeta(
                models: ['claude-cli:claude-sonnet-5-5-medium'],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('coordinator-cli-opencode')),
        findsOneWidget,
      );
      expect(find.text('opencode · chưa đăng nhập'), findsOneWidget);
      expect(find.byType(OpencodeBrandIcon), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
