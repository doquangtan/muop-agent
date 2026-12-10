import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

ModelQuotaBucket _bucket(String window, double fraction) => ModelQuotaBucket(
      bucketId: window,
      displayName: window == '5h' ? '5 giờ' : 'Tuần',
      description: '',
      window: window,
      remainingFraction: fraction,
      remainingPercent: fraction * 100,
      resetTime: '',
    );

Future<void> _pumpMobile(
  WidgetTester tester, {
  Map<String, QuotaReport> quotaReports = const {},
}) async {
  tester.view.physicalSize = const Size(360, 720);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF00897B),
        brightness: Brightness.light,
      ),
      home: Scaffold(
        body: ChatCanvasView(
          session: null,
          projects: const <ProjectWorkspace>[],
          selectedProject: null,
          availableAgents: const ['Coordinator'],
          availableModels: const ['agy:gemini-test'],
          quotaScope: 'agy',
          quotaReports: quotaReports,
          selectedAgent: 'Coordinator',
          selectedModel: 'agy:gemini-test',
          isNewConversationMode: true,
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
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 300));
}

Finder _ringFinder() => find.byWidgetPredicate(
      (w) => w is CustomPaint && '${w.painter.runtimeType}' == '_QuotaRingPainter',
    );

void main() {
  testWidgets('mobile quota chip draws a ring with the percent in the middle', (
    tester,
  ) async {
    await _pumpMobile(
      tester,
      quotaReports: {
        'agy': QuotaReport(
          provider: 'agy',
          groups: [
            ModelQuotaGroup(
              displayName: 'Gemini',
              description: '',
              buckets: [_bucket('weekly', 0.72), _bucket('5h', 0.1)],
            ),
          ],
        ),
      },
    );

    // Hai vòng: Tuần (72%) và 5h (10%), số % nằm giữa vòng
    expect(_ringFinder(), findsNWidgets(2));
    expect(find.text('72%'), findsOneWidget);
    expect(find.text('10%'), findsOneWidget);
    // Nhãn vẫn hiện bên phải vòng
    expect(find.text('Tuần'), findsOneWidget);
    expect(find.text('5h'), findsOneWidget);
  });

  testWidgets('mobile quota chip without data shows the text fallback, no ring', (
    tester,
  ) async {
    await _pumpMobile(tester);

    expect(_ringFinder(), findsNothing);
    expect(find.text('Quota —'), findsOneWidget);
  });
}
