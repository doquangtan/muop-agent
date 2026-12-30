import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';

/// Chip đang đồng bộ/tải nằm NGOÀI và PHÍA TRÊN `chat-dock-island`, căn giữa theo chiều ngang.
void _expectLoadingChipAboveDock(WidgetTester tester) {
  final bannerFinder = find.byKey(const Key('composer-blocked-banner'));
  final dockFinder = find.byKey(const Key('chat-dock-island'));
  expect(bannerFinder, findsOneWidget);
  expect(dockFinder, findsOneWidget);
  expect(find.descendant(of: dockFinder, matching: bannerFinder), findsNothing);

  final bannerRect = tester.getRect(bannerFinder);
  final dockRect = tester.getRect(dockFinder);
  expect(bannerRect.bottom, lessThanOrEqualTo(dockRect.top + 0.5));
  expect((bannerRect.center.dx - dockRect.center.dx).abs(), lessThan(2.0));
  expect(bannerRect.width, lessThan(dockRect.width * 0.6));
}

/// Khung chat bị khóa theo trạng thái đồng bộ: ô nhập bị khóa, có lý do hiển thị, và không gửi được tin.
void main() {
  Future<List<String>> pumpCanvas(
    WidgetTester tester, {
    String? syncBlockedReason,
    VoidCallback? onRetrySync,
  }) async {
    final sent = <String>[];
    tester.view.physicalSize = const Size(1200, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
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
            availableModels: const ['claude-cli:claude-haiku-5-5-low'],
            quotaScope: 'claude',
            quotaReports: const <String, QuotaReport>{},
            selectedAgent: 'Coordinator',
            selectedModel: 'claude-cli:claude-haiku-5-5-low',
            isNewConversationMode: true,
            isSending: false,
            activeStream: null,
            syncBlockedReason: syncBlockedReason,
            onRetrySync: onRetrySync,
            onSelectProject: (_) {},
            onSelectAgent: (_) {},
            onSelectModel: (_) {},
            onStartNewConversation: () {},
            onSendMessage: (text, _) => sent.add(text),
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
    return sent;
  }

  Finder composerField() => find.byWidgetPredicate(
    (w) =>
        w is TextField &&
        (w.decoration?.hintText?.startsWith('Ask anything') ?? false),
  );

  testWidgets('without a block the composer is enabled and shows no reason', (
    tester,
  ) async {
    await pumpCanvas(tester);

    expect(find.byKey(const Key('composer-blocked')), findsNothing);
    expect(tester.widget<TextField>(composerField()).enabled, isTrue);
  });

  testWidgets(
    'syncBlockedReason đang đồng bộ hiện spinner và khóa khung nhập',
    (tester) async {
      await pumpCanvas(
        tester,
        syncBlockedReason: 'Đang đồng bộ tin mới…',
        onRetrySync: () {},
      );

      expect(find.byKey(const Key('composer-blocked')), findsOneWidget);
      expect(find.text('Đang đồng bộ tin mới…'), findsOneWidget);
      expect(find.byKey(const Key('composer-blocked-spinner')), findsOneWidget);
      expect(find.byKey(const Key('composer-sync-retry-button')), findsNothing);
      expect(tester.widget<TextField>(composerField()).enabled, isFalse);
      _expectLoadingChipAboveDock(tester);
    },
  );

  testWidgets('syncBlockedReason mất kết nối tắt spinner và cho bấm Thử lại', (
    tester,
  ) async {
    var retried = 0;
    await pumpCanvas(
      tester,
      syncBlockedReason: 'Mất kết nối',
      onRetrySync: () => retried++,
    );

    expect(find.byKey(const Key('composer-blocked')), findsOneWidget);
    expect(find.text('Mất kết nối'), findsOneWidget);
    expect(find.byKey(const Key('composer-blocked-spinner')), findsNothing);
    final retryBtn = find.byKey(const Key('composer-sync-retry-button'));
    expect(retryBtn, findsOneWidget);
    expect(tester.widget<TextField>(composerField()).enabled, isFalse);

    // Banner lỗi vẫn nằm trong khung chat (bên trong chat-dock-island), không tách ra như chip tải,
    // và nút Thử lại nằm trong banner đó.
    final errorBanner = find.byKey(const Key('composer-blocked-banner'));
    final dockFinder = find.byKey(const Key('chat-dock-island'));
    expect(errorBanner, findsOneWidget);
    expect(find.descendant(of: dockFinder, matching: errorBanner), findsOneWidget);
    expect(find.descendant(of: errorBanner, matching: retryBtn), findsOneWidget);

    await tester.tap(retryBtn);
    await tester.pump();
    expect(retried, 1);
  });
}
