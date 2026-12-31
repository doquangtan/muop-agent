import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/widgets/ai_brand_icon.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/interactions/domain/interaction_entities.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

const _longModelBase = 'agy:gemini-4-argon-very-long-preview';
const _selectedModel = '$_longModelBase-medium';
const _availableModels = [
  '$_longModelBase-low',
  '$_longModelBase-medium',
  '$_longModelBase-high',
  'claude-cli:claude-sonnet-5-5',
];
const _modelLabels = {
  '$_longModelBase-low': 'Gemini 4 Argon Very Long Preview (Low)',
  '$_longModelBase-medium': 'Gemini 4 Argon Very Long Preview (Medium)',
  '$_longModelBase-high': 'Gemini 4 Argon Very Long Preview (High)',
  'claude-cli:claude-sonnet-5-5': 'Claude Sonnet 5.5',
};

QuotaReport _sampleQuota({
  bool needsVerification = false,
  bool includeReset = true,
}) {
  if (needsVerification) {
    return const QuotaReport(
      provider: 'agy',
      groups: [],
      error: 'Cần xác minh tài khoản Antigravity (Verification Required)',
      verificationUrl: 'https://example.com/verify',
    );
  }
  return QuotaReport.fromJson('agy', {
    'groups': [
      {
        'displayName': 'Gemini Models',
        'buckets': [
          {
            'window': 'weekly',
            'remainingPercent': 72,
            'resetTime': includeReset ? '2026-12-31T10:00:00Z' : '',
          },
          {
            'window': '5h',
            'remainingPercent': 48,
            'resetTime': includeReset ? '2026-12-28T20:00:00Z' : '',
          },
        ],
      },
    ],
  });
}

ConversationSession _sampleSession() {
  final now = DateTime(2026, 12, 28, 16);
  return ConversationSession(
    id: 'session-narrow-test',
    title: 'Narrow test',
    createdAt: now,
    updatedAt: now,
    status: AgentStatus.idle,
    currentPhase: AgentWorkflowPhase.contractDiscovery,
    steps: const [],
    subagentLanes: const [],
    filesTouched: const [],
    commandsRun: const [],
    totalInputTokens: 0,
    totalOutputTokens: 0,
    totalCacheTokens: 0,
    projectPath: '/tmp/project',
    projectName: 'project',
    contextTokens: 84000,
    contextModel: _selectedModel,
  );
}

Future<void> _pumpDesktopChatWidth(
  WidgetTester tester, {
  required double chatWidth,
  bool needsVerification = false,
  bool includeReset = true,
  bool withSession = true,
}) async {
  // Desktop viewport (>= 760) để isMobile == false giống khi mở Explore chia đôi màn hình.
  tester.view.physicalSize = const Size(1280, 800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF4C8DFF),
        brightness: Brightness.dark,
      ),
      home: Scaffold(
        body: Align(
          alignment: Alignment.centerRight,
          child: SizedBox(
            width: chatWidth,
            height: 800,
            child: ChatCanvasView(
              session: withSession ? _sampleSession() : null,
              projects: const <ProjectWorkspace>[],
              selectedProject: null,
              availableAgents: const ['Coordinator'],
              availableModels: _availableModels,
              modelLabels: _modelLabels,
              modelContextLimits: const {_selectedModel: 200000},
              quotaScope: 'agy',
              quotaModel: _selectedModel,
              quotaReports: {
                'agy': _sampleQuota(
                  needsVerification: needsVerification,
                  includeReset: includeReset,
                ),
              },
              selectedAgent: 'Coordinator',
              selectedModel: _selectedModel,
              isNewConversationMode: !withSession,
              isSending: false,
              activeStream: null,
              onSelectProject: (_) {},
              onSelectAgent: (_) {},
              onSelectModel: (_) {},
              onStartNewConversation: () {},
              onSendMessage: (_, _) {},
              onStopTurn: () {},
              onOpenFileBrowser: () {},
              onOpenChangesTab: () {},
              onInspectFileChange: (_, _) {},
              onDownloadFile: (_) {},
              onOpenDownloadedFile: (_) {},
              onFetchRetryConfig: (_) async => const ConversationRetryConfig(
                conversationId: 'session-narrow-test',
              ),
              onSaveRetryConfig: (_) async => (ok: true, message: 'OK'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  testWidgets(
    'thanh model desktop không tràn khi chat rộng 300px và ẩn icon memory',
    (tester) async {
      await _pumpDesktopChatWidth(tester, chatWidth: 300);

      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('model-selector-button')), findsOneWidget);
      expect(
        find.byKey(const Key('model-effort-selector-button')),
        findsOneWidget,
      );
      expect(find.byIcon(Icons.memory_rounded), findsNothing);
      expect(find.byType(AiBrandIcon), findsNothing);
    },
  );

  testWidgets('thanh model desktop không tràn khi chat rộng 260px', (
    tester,
  ) async {
    await _pumpDesktopChatWidth(tester, chatWidth: 260);

    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('model-selector-button')), findsOneWidget);
    expect(
      find.byKey(const Key('model-effort-selector-button')),
      findsOneWidget,
    );
    expect(find.byIcon(Icons.memory_rounded), findsNothing);
    expect(find.byType(AiBrandIcon), findsNothing);
    expect(find.byIcon(Icons.tune_rounded), findsOneWidget);
  });

  testWidgets(
    'thanh model desktop không tràn khi chat rộng 300px với chip cần xác minh',
    (tester) async {
      await _pumpDesktopChatWidth(
        tester,
        chatWidth: 300,
        needsVerification: true,
      );

      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('quota-verification-chip')), findsOneWidget);
      expect(find.byIcon(Icons.memory_rounded), findsNothing);
      expect(find.byType(AiBrandIcon), findsNothing);
    },
  );

  testWidgets(
    'thanh model desktop giữ nguyên bố cục (có icon memory và nhãn effort) khi chat rộng 700px',
    (tester) async {
      // Dùng session null và không kèm resetTime để tránh font Ahem (1em/ký tự)
      // làm rộng gấp đôi chuỗi trong Row desktop vốn có.
      await _pumpDesktopChatWidth(
        tester,
        chatWidth: 700,
        includeReset: false,
        withSession: false,
      );

      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('model-selector-button')), findsOneWidget);
      expect(
        find.byKey(const Key('model-effort-selector-button')),
        findsOneWidget,
      );
      // Icon của hãng (AiBrandIcon) thay icon memory khi biết model
      expect(find.byType(AiBrandIcon), findsOneWidget);
      expect(find.text('Medium'), findsOneWidget);
      expect(find.byIcon(Icons.tune_rounded), findsNothing);
    },
  );
}
