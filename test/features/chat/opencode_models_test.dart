import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/ai_brand_icon.dart';
import 'package:muop_agent/features/chat/domain/ask_questions.dart';
import 'package:muop_agent/features/chat/domain/handoff_model.dart';
import 'package:muop_agent/features/chat/domain/model_groups.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/chat/presentation/permission_mode_chip.dart';
import 'package:muop_agent/features/chat/presentation/quota_detail_sheet.dart';
import 'package:muop_agent/features/chat/presentation/turn_action_presenter.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

const List<String> _opencodeModels = [
  'opencode:opencode/deepseek-v4.1-flash-free',
  'opencode:opencode/deepseek-v4.1-flash-free#low',
  'opencode:opencode/deepseek-v4.1-flash-free#high',
  'opencode:muse/muse-glimmer-1.5',
  'opencode:muse/muse-glimmer-1.5#low',
  'claude-cli:claude-sonnet-5-5',
  'agy:gemini-4-argon-medium',
  'codex:gpt-6-sol-high',
];

const Map<String, String> _opencodeLabels = {
  'opencode:opencode/deepseek-v4.1-flash-free': 'DeepSeek V4.1 Flash Free',
  'opencode:opencode/deepseek-v4.1-flash-free#low':
      'DeepSeek V4.1 Flash Free#low',
  'opencode:opencode/deepseek-v4.1-flash-free#high':
      'DeepSeek V4.1 Flash Free#high',
  'opencode:muse/muse-glimmer-1.5': 'Muse Glimmer 1.5',
  'opencode:muse/muse-glimmer-1.5#low': 'Muse Glimmer 1.5#low',
  'claude-cli:claude-sonnet-5-5': 'Claude Sonnet 5.5',
  'agy:gemini-4-argon-medium': 'Gemini 4 Argon (Medium)',
  'codex:gpt-6-sol-high': 'GPT-6 Sol (High)',
};

Future<void> _pumpOpencodeCanvas(
  WidgetTester tester, {
  String selectedModel = 'opencode:opencode/deepseek-v4.1-flash-free#low',
  ValueChanged<String>? onSelected,
  ConversationSession? session,
  Map<String, QuotaReport> quotaReports = const {},
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF00897B),
        brightness: Brightness.dark,
      ),
      home: Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) => ChatCanvasView(
            session: session,
            projects: const <ProjectWorkspace>[],
            selectedProject: null,
            availableAgents: const ['Coordinator'],
            availableModels: _opencodeModels,
            modelLabels: _opencodeLabels,
            quotaScope: isOpencodeModelId(selectedModel)
                ? kOpencodeProvider
                : quotaScopeFromModel(selectedModel),
            quotaModel: selectedModel,
            quotaReports: quotaReports,
            selectedAgent: 'Coordinator',
            selectedModel: selectedModel,
            isNewConversationMode: session == null,
            isSending: false,
            activeStream: null,
            serverBaseUrl: '',
            onSelectProject: (_) {},
            onSelectAgent: (_) {},
            onSelectModel: (m) {
              setState(() => selectedModel = m);
              onSelected?.call(m);
            },
            onStartNewConversation: () {},
            onSendMessage: (_, _) {},
            onStopTurn: () {},
            onOpenFileBrowser: () {},
            onOpenChangesTab: () {},
            onInspectFileChange: (_, _) {},
            onDownloadFile: (_) {},
            onOpenDownloadedFile: (_) {},
          ),
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  group('opencode: bóc tách id model', () {
    test('parseOpencodeModelId tách providerID, modelID và variant đúng', () {
      final full = parseOpencodeModelId(
        'opencode:opencode/deepseek-v4.1-flash-free#low',
      );
      expect(full, isNotNull);
      expect(full!.providerId, 'opencode');
      expect(full.modelId, 'deepseek-v4.1-flash-free');
      expect(full.variant, 'low');
      expect(full.baseId, 'opencode:opencode/deepseek-v4.1-flash-free');

      final noVariant = parseOpencodeModelId('opencode:muse/muse-glimmer-1.5');
      expect(noVariant, isNotNull);
      expect(noVariant!.providerId, 'muse');
      expect(noVariant.modelId, 'muse-glimmer-1.5');
      expect(noVariant.variant, isNull);
      expect(noVariant.baseId, 'opencode:muse/muse-glimmer-1.5');
    });

    test('modelID chứa dấu / và @rev vẫn bóc tách đúng', () {
      final nested = parseOpencodeModelId('opencode:foo/a/b@rev#high');
      expect(nested, isNotNull);
      expect(nested!.providerId, 'foo');
      expect(nested.modelId, 'a/b@rev');
      expect(nested.variant, 'high');
      expect(nested.baseId, 'opencode:foo/a/b@rev');
    });

    test('id không hợp lệ trả về null', () {
      for (final bad in [
        'p/m',
        'opencode:/m',
        'opencode:p/',
        'opencode:p/m#',
        'opencode:p/m#a#b',
        'opencode:p/m with space',
        'opencode:',
        'codex:gpt-6-sol-high',
      ]) {
        expect(parseOpencodeModelId(bad), isNull, reason: bad);
      }
    });

    test('parseModelId không tách hậu tố -low/-high trong modelID của opencode', () {
      final parsed = parseModelId('opencode:muse/model-low');
      expect(parsed.groupId, 'opencode:muse/model-low');
      expect(parsed.effort, isNull);

      final withVariant = parseModelId('opencode:muse/model-low#high');
      expect(withVariant.groupId, 'opencode:muse/model-low');
      expect(withVariant.effort, 'high');
    });

    test('modelSupportsAccount trả false cho opencode', () {
      expect(
        modelSupportsAccount('opencode:opencode/deepseek-v4.1-flash-free'),
        isFalse,
      );
      expect(
        splitModelAccount('opencode:foo/a/b@rev#low'),
        (base: 'opencode:foo/a/b@rev#low', accountId: null),
      );
    });
  });

  group('opencode: nhóm model, nhãn và sắp xếp', () {
    test('gom biến thể về cùng nhóm, bỏ #variant ở nhãn server và giữ mặc định đầu', () {
      final groups = groupModels(_opencodeModels, _opencodeLabels);
      final deepseek = groups.firstWhere(
        (g) => g.id == 'opencode:opencode/deepseek-v4.1-flash-free',
      );
      expect(deepseek.label, 'DeepSeek V4.1 Flash Free');
      expect(deepseek.hasEffortChoices, isTrue);
      expect(deepseek.options.map((o) => o.effort).toList(), [
        null,
        'low',
        'high',
      ]);

      final muse = groups.firstWhere(
        (g) => g.id == 'opencode:muse/muse-glimmer-1.5',
      );
      expect(muse.label, 'Muse Glimmer 1.5');
      expect(muse.options.map((o) => o.effort).toList(), [null, 'low']);
    });

    test('fallback nhãn gọn khi server không gửi modelLabels', () {
      final groups = groupModels(
        const ['opencode:muse/muse-glimmer-1.5#high'],
        const {},
      );
      expect(groups.single.label, 'Muse Glimmer 1.5');
    });

    test('opencodeProviderLabel định dạng đẹp các providerID phổ biến và tùy chỉnh', () {
      expect(opencodeProviderLabel('opencode'), 'opencode');
      expect(opencodeProviderLabel('muse'), 'Muse');
      expect(opencodeProviderLabel('openai'), 'OpenAI');
      expect(opencodeProviderLabel('anthropic'), 'Anthropic');
      expect(opencodeProviderLabel('my-custom_ai'), 'My Custom Ai');
    });

    test('sortModelGroupsForSelection xếp Claude → Antigravity → Codex → opencode (gom theo providerID)', () {
      final groups = groupModels(
        const [
          'opencode:zeta/model-z',
          'codex:gpt-6-sol-high',
          'opencode:muse/muse-glimmer-1.5',
          'agy:gemini-4-argon-medium',
          'opencode:opencode/deepseek-v4.1-flash-free',
          'claude-cli:claude-sonnet-5-5',
          'opencode:alpha/model-a',
        ],
        const {},
      );
      final sorted = sortModelGroupsForSelection(groups)
          .map((g) => g.id)
          .toList();
      expect(sorted, [
        'claude-cli:claude-sonnet-5-5',
        'agy:gemini-4-argon',
        'codex:gpt-6-sol',
        'opencode:opencode/deepseek-v4.1-flash-free',
        'opencode:alpha/model-a',
        'opencode:muse/muse-glimmer-1.5',
        'opencode:zeta/model-z',
      ]);
    });

    test('formatModelDisplay hỗ trợ cả id đầy đủ và bước lịch sử thiếu tiền tố opencode:', () {
      expect(
        formatModelDisplay(
          'opencode:opencode/deepseek-v4.1-flash-free#low',
          labels: _opencodeLabels,
        ),
        'DeepSeek V4.1 Flash Free (Low)',
      );
      expect(
        formatModelDisplay(
          'opencode/deepseek-v4.1-flash-free',
          labels: _opencodeLabels,
          explicitEffort: 'high',
          provider: 'opencode',
        ),
        'DeepSeek V4.1 Flash Free (High)',
      );
    });
  });

  group('opencode: handoff, quyền, câu hỏi và context limit', () {
    test('providerOfModel và needsHandoff xử lý đúng opencode', () {
      expect(
        providerOfModel('opencode:opencode/deepseek-v4.1-flash-free#low'),
        'opencode',
      );
      expect(
        needsHandoff(
          model: 'opencode:muse/muse-glimmer-1.5',
          conversationId: 'ses_1',
          conversationSource: 'opencode',
        ),
        isFalse,
      );
      expect(
        needsHandoff(
          model: 'opencode:opencode/deepseek-v4.1-flash-free',
          conversationId: 'cid-claude',
          conversationSource: 'claude-cli',
        ),
        isTrue,
      );
      expect(
        needsHandoff(
          model: 'claude-cli:claude-sonnet-5-5',
          conversationId: 'ses_1',
          conversationSource: 'opencode',
        ),
        isTrue,
      );
    });

    test('permissionProviderOf, isAskQuestionTool và resolveModelContextLimit', () {
      expect(
        permissionProviderOf('opencode:opencode/deepseek-v4.1-flash-free#low'),
        'opencode',
      );
      expect(isAskQuestionTool('question'), isTrue);
      expect(
        resolveModelContextLimit(
          const {'opencode:opencode/deepseek-v4.1-flash-free': 200000},
          'opencode:opencode/deepseek-v4.1-flash-free#high',
        ),
        200000,
      );
    });

    test('resolveTurnModelLabel hiện đúng opencode · tên model (mức)', () {
      final step = AgentStep.fromJson({
        'stepIndex': 1,
        'source': 'MODEL',
        'type': 'PLANNER_RESPONSE',
        'status': 'DONE',
        'createdAt': '2027-01-01T00:00:00Z',
        'content': 'ok',
        'provider': 'opencode',
        'model': 'opencode/deepseek-v4.1-flash-free',
        'modelEffort': 'low',
      });
      expect(
        resolveTurnModelLabel([step]),
        'opencode · Deepseek V4.1 Flash Free (Low)',
      );
    });
  });

  group('opencode: widget bộ chọn model, quota và thẻ AI', () {
    testWidgets('bộ chọn model nhóm opencode theo providerID và đổi model + biến thể được', (
      tester,
    ) async {
      String? picked;
      await _pumpOpencodeCanvas(tester, onSelected: (m) => picked = m);

      // Thanh quota đầu chat hiện rõ không có dữ liệu quota (không lỗi, không hiện quota agy)
      expect(find.text('Không có dữ liệu quota'), findsOneWidget);
      expect(find.byType(OpencodeBrandIcon), findsWidgets);

      // Mở menu 2 bậc -> bậc 1 có mục opencode với nhãn "Không có quota"
      await tester.tap(find.byKey(const Key('model-selector-button')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('cli-option-local:opencode')), findsOneWidget);
      expect(
        find.byKey(const Key('cli-quota-none-local:opencode')),
        findsOneWidget,
      );

      // Bấm opencode -> bậc 2 gom nhóm theo providerID ('opencode', 'Muse')
      await tester.tap(find.byKey(const Key('cli-option-local:opencode')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('opencode-provider-header-opencode')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('opencode-provider-header-muse')),
        findsOneWidget,
      );
      expect(find.text('Muse'), findsOneWidget);

      // Chọn Muse Glimmer 1.5 -> giữ biến thể 'low' đang chọn
      await tester.tap(
        find.byKey(const Key('model-option-opencode:muse/muse-glimmer-1.5')),
      );
      await tester.pumpAndSettle();
      expect(picked, 'opencode:muse/muse-glimmer-1.5#low');

      // Mở ô biến thể và chuyển về Mặc định (base model không có #variant)
      await tester.tap(find.byKey(const Key('model-effort-selector-button')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Mặc định').last);
      await tester.pumpAndSettle();
      expect(picked, 'opencode:muse/muse-glimmer-1.5');
      expect(tester.takeException(), isNull);
    });

    testWidgets('bấm thanh quota opencode mở QuotaDetailSheet đúng nhãn opencode', (
      tester,
    ) async {
      await _pumpOpencodeCanvas(tester);
      await tester.tap(find.text('Không có dữ liệu quota'));
      await tester.pumpAndSettle();
      expect(find.byType(QuotaDetailSheet), findsOneWidget);
      expect(find.text('opencode'), findsOneWidget);
      expect(find.text('Antigravity (agy)'), findsNothing);
      expect(find.text('Không có dữ liệu quota'), findsWidgets);
    });

    testWidgets('thẻ AI bước opencode hiện biểu tượng, provider opencode và nhãn model', (
      tester,
    ) async {
      final session = ConversationSession.fromJson({
        'id': 'ses_opencode_1',
        'title': 'Phiên opencode thử',
        'createdAt': '2027-01-01T00:00:00Z',
        'updatedAt': '2027-01-01T00:01:00Z',
        'status': 'completed',
        'source': 'opencode',
        'selectedModel': 'opencode:opencode/deepseek-v4.1-flash-free#low',
        'projectName': 'muop-agent',
        'projectPath': '/home/john/Documents/muop-ecosystem/muop-agent',
        'steps': [
          {
            'stepIndex': 0,
            'source': 'USER',
            'type': 'USER_INPUT',
            'status': 'DONE',
            'createdAt': '2027-01-01T00:00:00Z',
            'content': 'Xin chào',
          },
          {
            'stepIndex': 1,
            'source': 'MODEL',
            'type': 'PLANNER_RESPONSE',
            'status': 'DONE',
            'createdAt': '2027-01-01T00:00:05Z',
            'content': 'Chào bạn!',
            'provider': 'opencode',
            'model': 'opencode/deepseek-v4.1-flash-free',
            'modelEffort': 'low',
          },
        ],
      });

      await _pumpOpencodeCanvas(tester, session: session);
      expect(find.text('opencode · '), findsOneWidget);
      expect(find.text('DeepSeek V4.1 Flash Free (Low)'), findsOneWidget);
      expect(find.byType(OpencodeBrandIcon), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('ProviderBrandIcon và ProviderBrandBadge dùng token màu tertiary cho opencode', (
      tester,
    ) async {
      final theme = buildAppTheme(
        seedColor: const Color(0xFF00897B),
        brightness: Brightness.dark,
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: const Scaffold(
            body: Row(
              children: [
                ProviderBrandIcon(providerKey: 'opencode', size: 18),
                ProviderBrandBadge(providerKey: 'opencode', label: 'opencode'),
              ],
            ),
          ),
        ),
      );
      expect(find.byType(OpencodeBrandIcon), findsNWidgets(2));
      expect(find.text('opencode'), findsOneWidget);
      final badgeText = tester.widget<Text>(find.text('opencode'));
      expect(badgeText.style?.color, theme.colorScheme.tertiary);
    });
  });
}
