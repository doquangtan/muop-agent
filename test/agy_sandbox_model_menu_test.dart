import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

Future<void> pumpCanvas(
  WidgetTester tester, {
  String selectedModel = 'claude-cli:claude-sonnet-5-5',
  ValueChanged<String>? onSelected,
  List<AgySandboxModelSet> agySandboxModels = const [],
  String? agyAccountId,
  ValueChanged<String?>? onAccountChanged,
  bool isNewConversation = true,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF00897B),
        brightness: Brightness.light,
      ),
      home: Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) => ChatCanvasView(
            session: null,
            projects: const <ProjectWorkspace>[],
            selectedProject: null,
            availableAgents: const ['Coordinator'],
            availableModels: const [
              'claude-cli:claude-sonnet-5-5',
              'agy:gemini-4-argon-medium',
            ],
            modelLabels: const {
              'claude-cli:claude-sonnet-5-5': 'Claude Sonnet 5.5',
              'agy:gemini-4-argon-medium': 'Gemini 4 Argon (Medium)',
            },
            quotaScope: quotaScopeFromModel(selectedModel),
            quotaModel: selectedModel,
            quotaReports: const {},
            selectedAgent: 'Coordinator',
            selectedModel: selectedModel,
            agyAccountId: agyAccountId,
            agySandboxModels: agySandboxModels,
            onAgyAccountChanged: onAccountChanged,
            isNewConversationMode: isNewConversation,
            isSending: false,
            activeStream: null,
            peerHost: 'MacBook.local',
            serverBaseUrl: '',
            isPeerSession: false,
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

Finder cli(String id) => find.byKey(Key('cli-option-$id'));

void main() {
  // Model của tài khoản agy sandbox "Dev" nằm trong menu với nhóm riêng, chọn được model và tài khoản
  const devModels = AgySandboxModelSet(
    accountId: 'sb-dev',
    label: 'Dev',
    modelIds: ['agy:gemini-4-argon-medium', 'agy:gemini-4-carbon-high'],
  );

  testWidgets(
    'Menu model hiện CLI của tài khoản sandbox và chọn đúng model + tài khoản',
    (tester) async {
      String? picked;
      String? accountPicked = 'unset';
      await pumpCanvas(
        tester,
        agySandboxModels: const [devModels],
        onSelected: (m) => picked = m,
        onAccountChanged: (id) => accountPicked = id,
      );
      await tester.tap(find.byKey(const Key('model-selector-button')));
      await tester.pumpAndSettle();

      // Có mục CLI riêng cho Dev, ngay sau Agy của tài khoản chính
      expect(cli('local:agy@sb-dev'), findsOneWidget);
      await tester.tap(cli('local:agy@sb-dev'));
      await tester.pumpAndSettle();

      // Nhóm của Dev có id namespaced nên không đụng nhóm tài khoản chính cùng model
      expect(
        find.byKey(const Key('model-option-sb-dev|agy:gemini-4-argon')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const Key('model-option-sb-dev|agy:gemini-4-argon')),
      );
      await tester.pumpAndSettle();

      expect(picked, 'agy:gemini-4-argon-medium');
      expect(accountPicked, 'sb-dev');
    },
  );

  testWidgets(
    'Chọn model của tài khoản chính sẽ bỏ tài khoản sandbox đã chọn',
    (tester) async {
      String? picked;
      String? accountPicked = 'unset';
      await pumpCanvas(
        tester,
        selectedModel: 'agy:gemini-4-argon-medium',
        agyAccountId: 'sb-dev',
        agySandboxModels: const [devModels],
        onSelected: (m) => picked = m,
        onAccountChanged: (id) => accountPicked = id,
      );
      await tester.tap(find.byKey(const Key('model-selector-button')));
      await tester.pumpAndSettle();
      // Đang chọn Dev: CLI Dev được đánh dấu hiện tại (mục Agy chính không)
      await tester.tap(cli('local:agy'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('model-option-agy:gemini-4-argon')),
      );
      await tester.pumpAndSettle();
      expect(picked, 'agy:gemini-4-argon-medium');
      expect(accountPicked, isNull);
    },
  );

  testWidgets('Không có tài khoản sandbox thì menu không có CLI sandbox', (
    tester,
  ) async {
    await pumpCanvas(tester);
    await tester.tap(find.byKey(const Key('model-selector-button')));
    await tester.pumpAndSettle();
    expect(cli('local:agy'), findsOneWidget);
    expect(find.byKey(const Key('cli-option-local:agy@sb-dev')), findsNothing);
  });

  testWidgets('Nhãn CLI sandbox là "Agy · <tên>" và chọn được khi chat mới', (
    tester,
  ) async {
    await pumpCanvas(tester, agySandboxModels: const [devModels]);
    await tester.tap(find.byKey(const Key('model-selector-button')));
    await tester.pumpAndSettle();
    expect(find.text('Agy · Dev'), findsOneWidget);
    expect(find.text('Dev · Agy'), findsNothing);
    expect(
      find.byKey(const Key('cli-disabled-reason-local:agy@sb-dev')),
      findsNothing,
    );
  });

  testWidgets(
    'Chat đã có lượt: CLI sandbox chọn được và báo đổi tài khoản (bàn giao liên tục)',
    (tester) async {
      String? picked;
      String? accountPicked = 'unset';
      await pumpCanvas(
        tester,
        agySandboxModels: const [devModels],
        isNewConversation: false,
        onSelected: (m) => picked = m,
        onAccountChanged: (id) => accountPicked = id,
      );
      await tester.tap(find.byKey(const Key('model-selector-button')));
      await tester.pumpAndSettle();
      expect(find.text('Agy · Dev'), findsOneWidget);
      expect(
        find.byKey(const Key('cli-disabled-reason-local:agy@sb-dev')),
        findsNothing,
      );
      expect(find.text('Chỉ chọn được ở chat mới'), findsNothing);
      await tester.tap(cli('local:agy@sb-dev'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('model-option-sb-dev|agy:gemini-4-argon')),
      );
      await tester.pumpAndSettle();
      expect(picked, 'agy:gemini-4-argon-medium');
      expect(accountPicked, 'sb-dev');
    },
  );
}
