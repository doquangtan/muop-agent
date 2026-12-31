import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/ai_brand.dart';
import 'package:muop_agent/core/widgets/ai_brand_icon.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/subagents/data/subagent_repository.dart';
import 'package:muop_agent/features/subagents/domain/subagent_detail_models.dart';
import 'package:muop_agent/features/subagents/presentation/subagent_detail_view.dart';

class _Repo extends SubagentRepository {
  _Repo(this.detail);

  final SubagentDetail detail;

  @override
  Future<SubagentDetailFetchResult> fetchDetail(
    String serverAddress, {
    String taskId = '',
    String childId = '',
    String parentId = '',
    String laneId = '',
    String planId = '',
    String planTaskId = '',
  }) async => SubagentDetailFetchResult(ok: true, detail: detail);
}

SubagentDetail _detail(String model) => SubagentDetail(
  id: 'c1',
  taskId: 'dt-1',
  childConversationId: 'c1',
  parentId: 'root-1',
  rootConversationId: 'root-1',
  name: 'T1 · Việc thử',
  role: 'backend',
  targetRepo: 'muop-agent',
  status: AgentStatus.completed,
  isDelegated: true,
  depth: 1,
  provider: '',
  assignedModel: model,
  reasoningEffort: 'high',
  prompt: 'p',
  currentActionText: '',
  currentToolName: '',
  startedAt: DateTime.now(),
  updatedAt: DateTime.now(),
  totalInputTokens: 1,
  totalOutputTokens: 1,
  totalCacheTokens: 0,
  steps: const <AgentStep>[],
  filesTouched: const [],
  fallbackAttempts: 0,
  fallbackHistory: const [],
  summary: '',
  error: '',
);

void main() {
  group('AiBrand', () {
    test('hãng theo CLI chạy model, kể cả model Claude chạy qua agy', () {
      expect(
        AiBrand.ofModel('claude-cli:claude-sonnet-5-5-high'),
        AiBrand.claude,
      );
      expect(AiBrand.ofModel('codex:gpt-6.2-sol-high'), AiBrand.codex);
      expect(
        AiBrand.ofModel('agy:gemini-4-neon-high@sb-1'),
        AiBrand.antigravity,
      );
      expect(
        AiBrand.ofModel('agy:claude-sonnet-5-5-high'),
        AiBrand.antigravity,
        reason: 'agy:claude-* chạy trên Antigravity',
      );
      expect(AiBrand.ofModel(''), isNull);
      expect(AiBrand.ofModel('lạ:xyz'), isNull);
      expect(AiBrand.ofProviderKey('codex-cli'), AiBrand.codex);
    });

    test('mỗi hãng một màu riêng lấy từ AiBrandPalette', () {
      expect(AiBrand.claude.color, AiBrandPalette.claude);
      expect(AiBrand.codex.color, AiBrandPalette.codex);
      expect(AiBrand.antigravity.color, AiBrandPalette.antigravity);
      expect(
        {
          AiBrandPalette.claude,
          AiBrandPalette.codex,
          AiBrandPalette.antigravity,
        }.length,
        3,
      );
    });

    testWidgets('AiBrandIcon vẽ được cả ba hãng', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Row(
            children: [
              for (final b in AiBrand.values) AiBrandIcon(brand: b, size: 24),
            ],
          ),
        ),
      );
      expect(find.byType(AiBrandIcon), findsNWidgets(3));
      expect(tester.takeException(), isNull);
    });
  });

  group('chip trong chi tiết công việc cùng màu hãng', () {
    Future<void> pump(WidgetTester tester, String model) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final d = _detail(model);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SubagentDetailView(
              source: SubagentDetailSource(
                initial: d,
                parentConversationId: 'root-1',
              ),
              serverAddress: '',
              repository: _Repo(d),
              accountLabels: const {'sb-1': 'Phụ'},
              childStream: const Stream<dynamic>.empty(),
              planStream: const Stream<dynamic>.empty(),
              sessionUpdateStream: const Stream<dynamic>.empty(),
              connectEvents: const Stream<void>.empty(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Color? textColor(WidgetTester tester, String key) => tester
        .widget<Text>(
          find.descendant(
            of: find.byKey(Key(key)),
            matching: find.byType(Text),
          ),
        )
        .style
        ?.color;

    for (final c in <(String, AiBrand)>[
      ('claude-cli:claude-sonnet-5-5-high', AiBrand.claude),
      ('codex:gpt-6.2-sol-high@sb-1', AiBrand.codex),
      ('agy:gemini-4-carbon-high@sb-1', AiBrand.antigravity),
      ('agy:gemini-4-carbon-high', AiBrand.antigravity),
    ]) {
      testWidgets(
        '${c.$1}: model, tài khoản, mức suy nghĩ cùng màu ${c.$2.label}',
        (tester) async {
          await pump(tester, c.$1);
          for (final k in [
            'subagent-model-chip',
            'subagent-account-chip',
            'subagent-effort-chip',
          ]) {
            expect(textColor(tester, k), c.$2.color, reason: k);
          }
          expect(
            find.descendant(
              of: find.byKey(const Key('subagent-model-chip')),
              matching: find.byType(AiBrandIcon),
            ),
            findsOneWidget,
          );
        },
      );
    }
  });
}
