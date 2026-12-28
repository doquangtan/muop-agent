import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/state/setup_check_provider.dart';
import 'package:muop_agent/core/state/split_layout_provider.dart';
import 'package:muop_agent/core/state/split_tools_provider.dart';
import 'package:muop_agent/core/storage/local_config_store.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/desktop_panel.dart';
import 'package:muop_agent/core/widgets/glass_scaffold.dart';
import 'package:muop_agent/core/widgets/resizable_split.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/dashboard/presentation/dashboard_screen.dart';
import 'package:muop_agent/features/docker/presentation/docker_screen.dart';
import 'package:muop_agent/features/processes/presentation/process_screen.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/projects/presentation/explore_panel_screen.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/screen/presentation/screen_stream_screen.dart';
import 'package:muop_agent/features/ssh/presentation/ssh_hosts_screen.dart';

void main() {
  late Directory tempConfigDir;

  setUp(() async {
    tempConfigDir = await Directory.systemTemp.createTemp(
      'muop_split_tools_test_',
    );
    LocalConfigStore.resetForTest();
    LocalConfigStore.testDirectoryOverride = tempConfigDir;
  });

  tearDown(() async {
    LocalConfigStore.resetForTest();
    if (await tempConfigDir.exists()) {
      await tempConfigDir.delete(recursive: true);
    }
  });

  group('SplitToolsConfig & SplitToolsNotifier', () {
    test(
      'mặc định bật chia đôi cả 5 công cụ và lưu bền vững qua LocalConfigStore',
      () async {
        final container = ProviderContainer();
        addTearDown(container.dispose);

        expect(container.read(splitToolsProvider), SplitToolsConfig.defaults);
        expect(container.read(splitToolsProvider).enabledCount, 5);
        for (final kind in SplitToolKind.values) {
          expect(container.read(splitToolsProvider).isEnabled(kind), isTrue);
        }

        final notifier = container.read(splitToolsProvider.notifier);
        notifier.setToolEnabled(SplitToolKind.docker, false);
        notifier.toggleTool(SplitToolKind.screen);

        final updated = container.read(splitToolsProvider);
        expect(updated.ssh, isTrue);
        expect(updated.docker, isFalse);
        expect(updated.processes, isTrue);
        expect(updated.screen, isFalse);
        expect(updated.explore, isTrue);
        expect(updated.enabledCount, 3);

        await Future<void>.delayed(const Duration(milliseconds: 80));

        final reloaded = await SplitToolsNotifier.loadSavedConfig();
        expect(reloaded, updated);
      },
    );

    test('fromJson mặc định true cho khóa bị thiếu', () {
      final cfg = SplitToolsConfig.fromJson({'ssh': false});
      expect(cfg.ssh, isFalse);
      expect(cfg.docker, isTrue);
      expect(cfg.processes, isTrue);
      expect(cfg.screen, isTrue);
      expect(cfg.explore, isTrue);
    });
  });

  group('GlassScreenScaffold split checkbox', () {
    testWidgets(
      'hiện checkbox Chia đôi trên desktop khi PanelScope hỗ trợ và ẩn khi null',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        bool split = true;
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(
              seedColor: const Color(0xFF4C8DFF),
              brightness: Brightness.dark,
            ),
            home: StatefulBuilder(
              builder: (context, setState) => PanelScope(
                open: (_) async {},
                close: () {},
                splitEnabled: split,
                onSplitChanged: (v) => setState(() => split = v),
                child: const GlassScreenScaffold(
                  title: 'Máy SSH',
                  body: Center(child: Text('Nội dung')),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final checkboxFinder = find.byKey(const Key('panel-split-checkbox'));
        expect(checkboxFinder, findsOneWidget);
        expect(find.text('Chia đôi'), findsOneWidget);
        expect(tester.widget<Checkbox>(checkboxFinder).value, isTrue);

        await tester.tap(checkboxFinder);
        await tester.pump();
        expect(split, isFalse);
        expect(tester.widget<Checkbox>(checkboxFinder).value, isFalse);

        // Khi splitEnabled == null (ví dụ màn Cài đặt) thì không hiện checkbox
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(
              seedColor: const Color(0xFF4C8DFF),
              brightness: Brightness.dark,
            ),
            home: PanelScope(
              open: (_) async {},
              close: () {},
              child: const GlassScreenScaffold(
                title: 'Cài đặt',
                body: SizedBox.shrink(),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byKey(const Key('panel-split-checkbox')), findsNothing);
      },
    );

    testWidgets('không tràn layout khi panel hẹp (< 440px)', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(
            seedColor: const Color(0xFF4C8DFF),
            brightness: Brightness.dark,
          ),
          home: Center(
            child: SizedBox(
              width: 360,
              height: 600,
              child: PanelScope(
                open: (_) async {},
                close: () {},
                splitEnabled: true,
                onSplitChanged: (_) {},
                child: GlassScreenScaffold(
                  title: 'Tiêu đề dài của panel chia đôi',
                  actions: [
                    IconButton(
                      onPressed: () {},
                      icon: const Icon(Icons.refresh_rounded),
                    ),
                  ],
                  body: const SizedBox.shrink(),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('panel-split-checkbox')), findsOneWidget);
      expect(find.text('Chia đôi'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('DashboardScreen split tools & checkboxes', () {
    testWidgets(
      'tuỳ biến checkbox trong sidebar và chia đôi SSH / Docker / Tiến trình / Màn hình / Explore với chat; không tự hiện explore hay nút explore trên appbar',
      (tester) async {
        tester.view.physicalSize = const Size(1400, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        addTearDown(container.dispose);
        addTearDown(AppDependencies.socket.disconnect);
        container
            .read(setupCheckedAddressProvider.notifier)
            .mark('127.0.0.1:1');

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: buildAppTheme(
                seedColor: const Color(0xFF4C8DFF),
                brightness: Brightness.dark,
              ),
              home: DashboardScreenView(
                serverAddress: '127.0.0.1:1',
                isDarkMode: true,
                onToggleTheme: () {},
                seedColor: const Color(0xFF4C8DFF),
                onSeedColorChanged: (_) {},
              ),
            ),
          ),
        );
        await tester.pump();

        // Không còn tự hiện explorer nổi khi chọn/xem conversation, và không còn nút explorer trên appbar
        expect(
          find.byKey(const Key('desktop-floating-explorer')),
          findsNothing,
        );
        expect(find.byTooltip('Ẩn/Hiện explorer thư mục'), findsNothing);

        // Mở danh sách checkbox tuỳ biến trong sidebar
        await tester.tap(find.byKey(const Key('split-customizer-toggle')));
        await tester.pumpAndSettle();

        for (final kind in SplitToolKind.values) {
          final cb = find.byKey(Key('split-tool-checkbox-${kind.id}'));
          expect(cb, findsOneWidget);
          expect(tester.widget<Checkbox>(cb).value, isTrue);
        }

        // Mở từng công cụ: mặc định đều chia đôi với chat qua ResizableSplitView
        final toolChecks = <(SplitToolKind, Type)>[
          (SplitToolKind.ssh, SshHostsScreen),
          (SplitToolKind.docker, DockerHostsScreen),
          (SplitToolKind.processes, ProcessHostsScreen),
          (SplitToolKind.screen, ScreenStreamScreen),
          (SplitToolKind.explore, ExplorePanelScreen),
        ];

        for (final (kind, screenType) in toolChecks) {
          await tester.tap(find.byKey(Key('sidebar-tool-${kind.id}')));
          await tester.pump();
          await tester.pump();

          final splitView = tester.widget<ResizableSplitView>(
            find.byType(ResizableSplitView),
          );
          expect(
            splitView.showLeft,
            isTrue,
            reason: '${kind.label} phải chia đôi',
          );
          expect(splitView.key, ValueKey('split-${kind.id}'));
          final expectedFraction = SplitLayoutConfig.defaultFractionForKind(
            kind,
          );
          expect(
            splitView.initialLeftFraction,
            closeTo(expectedFraction, 0.001),
          );
          expect(
            splitView.defaultLeftFraction,
            closeTo(expectedFraction, 0.001),
          );
          if (kind == SplitToolKind.explore) {
            expect(splitView.minLeftWidth, 480);
            expect(splitView.minRightWidth, 300);
          } else {
            expect(splitView.minLeftWidth, 300);
            expect(splitView.minRightWidth, 360);
          }
          expect(find.byType(screenType), findsOneWidget);
          expect(find.byKey(const Key('panel-split-checkbox')), findsOneWidget);
          // Chỉ dùng 1 AppBar chung ở trên khi chia đôi, không có AppBar thứ hai bên trong panel
          expect(
            find.byKey(const Key('shared-split-tool-header')),
            findsOneWidget,
          );
          expect(
            find.byKey(const Key('glass-header-title-pill')),
            findsNothing,
          );
        }

        // Khi đang chia đôi, bấm New Conversation (hoặc chọn conversation) không tắt chia đôi
        await tester.tap(find.byTooltip('New Conversation').first);
        await tester.pump();
        expect(find.byType(ExplorePanelScreen), findsOneWidget);
        expect(
          tester
              .widget<ResizableSplitView>(find.byType(ResizableSplitView))
              .showLeft,
          isTrue,
        );

        // Bỏ chọn checkbox của Explore ngay trên header -> chuyển sang toàn vùng và hiện AppBar riêng của panel
        await tester.tap(find.byKey(const Key('panel-split-checkbox')));
        await tester.pump();

        expect(container.read(splitToolsProvider).explore, isFalse);
        expect(find.byType(ResizableSplitView), findsNothing);
        expect(find.byType(ExplorePanelScreen), findsOneWidget);
        expect(find.byKey(const Key('shared-split-tool-header')), findsNothing);
        expect(
          find.byKey(const Key('glass-header-title-pill')),
          findsOneWidget,
        );
        expect(
          tester
              .widget<Checkbox>(
                find.byKey(const Key('split-tool-checkbox-explore')),
              )
              .value,
          isFalse,
        );

        // Bật lại checkbox trong sidebar -> chia đôi lại với chat ngay lập tức và quay lại 1 AppBar chung
        await tester.tap(find.byKey(const Key('split-tool-checkbox-explore')));
        await tester.pump();
        await tester.pump();

        expect(container.read(splitToolsProvider).explore, isTrue);
        expect(
          tester
              .widget<ResizableSplitView>(find.byType(ResizableSplitView))
              .showLeft,
          isTrue,
        );
        expect(find.byType(ExplorePanelScreen), findsOneWidget);
        expect(
          find.byKey(const Key('shared-split-tool-header')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('glass-header-title-pill')), findsNothing);
        expect(tester.takeException(), isNull);

        // Ngắt socket và đẩy qua timer chờ kết nối của socket_io_client
        await tester.pumpWidget(const SizedBox.shrink());
        AppDependencies.socket.disconnect();
        await tester.pump(const Duration(seconds: 25));
      },
    );

    testWidgets(
      'ChatCanvasView không tràn layout trong khung chia đôi hẹp 400px trên desktop',
      (tester) async {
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
              body: ResizableSplitView(
                showLeft: true,
                minLeftWidth: 300,
                minRightWidth: 360,
                initialLeftFraction: 0.65,
                left: const SizedBox.expand(),
                right: ChatCanvasView(
                  session: null,
                  projects: const <ProjectWorkspace>[],
                  selectedProject: null,
                  availableAgents: const ['Coordinator'],
                  availableModels: const [
                    'claude-cli:claude-sonnet-5-5-medium',
                  ],
                  quotaScope: 'claude',
                  quotaReports: const <String, QuotaReport>{},
                  selectedAgent: 'Coordinator',
                  selectedModel: 'claude-cli:claude-sonnet-5-5-medium',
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
                  onOpenTurnAgentMap: (_) {},
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.byKey(const Key('composer-text-field')), findsOneWidget);
        // Agent map không còn ở chatbox: chỉ hiện ở chip của lượt có sub-agent
        expect(find.text('Agent map'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
