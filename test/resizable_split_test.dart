import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/state/setup_check_provider.dart';
import 'package:muop_agent/core/state/split_layout_provider.dart';
import 'package:muop_agent/core/state/split_tools_provider.dart';
import 'package:muop_agent/core/storage/local_config_store.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/resizable_split.dart';
import 'package:muop_agent/features/dashboard/presentation/dashboard_screen.dart';
import 'package:muop_agent/features/projects/presentation/explore_panel_screen.dart';
import 'package:muop_agent/features/ssh/presentation/ssh_hosts_screen.dart';

class _BuildCountingBox extends StatelessWidget {
  const _BuildCountingBox({
    super.key,
    required this.onBuild,
    required this.label,
  });

  final VoidCallback onBuild;
  final String label;

  @override
  Widget build(BuildContext context) {
    onBuild();
    return ColoredBox(
      color: context.scheme.surfaceContainer,
      child: Center(child: Text(label)),
    );
  }
}

void main() {
  late Directory tempConfigDir;

  setUp(() async {
    tempConfigDir = await Directory.systemTemp.createTemp(
      'muop_resizable_split_test_',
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

  Widget wrapApp(Widget child, {bool disableAnimations = false}) {
    return MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF4C8DFF),
        brightness: Brightness.dark,
      ),
      home: MediaQuery(
        data: MediaQueryData(
          size: const Size(1280, 800),
          disableAnimations: disableAnimations,
        ),
        child: Scaffold(body: child),
      ),
    );
  }

  group('SplitLayoutConfig & SplitLayoutNotifier', () {
    test('mặc định Explore 0.70 và các công cụ khác 0.50; set/reset lưu bền vững qua LocalConfigStore', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final initial = container.read(splitLayoutProvider);
      expect(
        initial.fractionForKind(SplitToolKind.explore),
        closeTo(0.70, 0.001),
      );
      expect(initial.fractionForKind(SplitToolKind.ssh), closeTo(0.50, 0.001));
      expect(
        initial.fractionForKind(SplitToolKind.docker),
        closeTo(0.50, 0.001),
      );
      expect(
        initial.fractionForKind(SplitToolKind.processes),
        closeTo(0.50, 0.001),
      );
      expect(
        initial.fractionForKind(SplitToolKind.screen),
        closeTo(0.50, 0.001),
      );

      final notifier = container.read(splitLayoutProvider.notifier);
      notifier.setToolFraction(SplitToolKind.explore, 0.62);
      notifier.setToolFraction(SplitToolKind.ssh, 0.45);
      expect(
        container
            .read(splitLayoutProvider)
            .fractionForKind(SplitToolKind.explore),
        closeTo(0.62, 0.001),
      );
      expect(
        container.read(splitLayoutProvider).fractionForKind(SplitToolKind.ssh),
        closeTo(0.45, 0.001),
      );

      await Future<void>.delayed(const Duration(milliseconds: 80));
      final reloaded = await SplitLayoutNotifier.loadSavedConfig();
      expect(
        reloaded.fractionForKind(SplitToolKind.explore),
        closeTo(0.62, 0.001),
      );
      expect(reloaded.fractionForKind(SplitToolKind.ssh), closeTo(0.45, 0.001));

      // Reset Explore về mặc định 0.70 nhưng vẫn giữ SSH
      notifier.resetToolFraction(SplitToolKind.explore);
      expect(
        container
            .read(splitLayoutProvider)
            .fractionForKind(SplitToolKind.explore),
        closeTo(0.70, 0.001),
      );
      expect(
        container.read(splitLayoutProvider).fractionForKind(SplitToolKind.ssh),
        closeTo(0.45, 0.001),
      );

      await Future<void>.delayed(const Duration(milliseconds: 80));
      final reloadedAfterReset = await SplitLayoutNotifier.loadSavedConfig();
      expect(
        reloadedAfterReset.fractionForKind(SplitToolKind.explore),
        closeTo(0.70, 0.001),
      );
      expect(
        reloadedAfterReset.fractionForKind(SplitToolKind.ssh),
        closeTo(0.45, 0.001),
      );
    });

    test('tự nạp lại tỉ lệ đã lưu khi tạo ProviderContainer mới', () async {
      await LocalConfigStore.writeJson('muop_agent_split_layout_config.json', {
        'explore': 0.64,
        'docker': 0.42,
      });

      final container = ProviderContainer();
      addTearDown(container.dispose);

      // Kích hoạt build() và chờ nạp từ đĩa
      container.read(splitLayoutProvider);
      await Future<void>.delayed(const Duration(milliseconds: 80));

      final loaded = container.read(splitLayoutProvider);
      expect(
        loaded.fractionForKind(SplitToolKind.explore),
        closeTo(0.64, 0.001),
      );
      expect(
        loaded.fractionForKind(SplitToolKind.docker),
        closeTo(0.42, 0.001),
      );
      expect(loaded.fractionForKind(SplitToolKind.ssh), closeTo(0.50, 0.001));
    });
  });

  group('ResizableSplitView', () {
    void setDesktopSurface(WidgetTester tester) {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
    }

    testWidgets(
      'kéo đổi tỉ lệ mượt, không rebuild cây con nặng và chỉ gọi onFractionChanged khi kết thúc kéo',
      (tester) async {
        setDesktopSurface(tester);
        var leftBuilds = 0;
        var rightBuilds = 0;
        final reported = <double>[];

        await tester.pumpWidget(
          wrapApp(
            Center(
              child: SizedBox(
                width: 1010,
                height: 600,
                child: ResizableSplitView(
                  initialLeftFraction: 0.5,
                  defaultLeftFraction: 0.7,
                  minLeftWidth: 200,
                  minRightWidth: 200,
                  dividerWidth: 10,
                  onFractionChanged: reported.add,
                  left: _BuildCountingBox(
                    key: const Key('left-pane'),
                    label: 'Left',
                    onBuild: () => leftBuilds++,
                  ),
                  right: _BuildCountingBox(
                    key: const Key('right-pane'),
                    label: 'Right',
                    onBuild: () => rightBuilds++,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(
          tester.getSize(find.byKey(const Key('left-pane'))).width,
          closeTo(500, 0.5),
        );
        expect(
          tester.getSize(find.byKey(const Key('right-pane'))).width,
          closeTo(500, 0.5),
        );
        expect(leftBuilds, 1);
        expect(rightBuilds, 1);

        final dividerFinder = find.byKey(const Key('resizable-split-divider'));
        expect(tester.getSize(dividerFinder).width, greaterThanOrEqualTo(8));

        // Kéo nhiều bước liên tiếp: chưa kết thúc kéo thì không gọi callback
        final gesture = await tester.startGesture(
          tester.getCenter(dividerFinder),
        );
        // Bước đầu vượt touch slop (18px) để bắt đầu kéo
        await gesture.moveBy(const Offset(20, 0));
        await tester.pump();
        await gesture.moveBy(const Offset(50, 0));
        await tester.pump();
        await gesture.moveBy(const Offset(50, 0));
        await tester.pump();
        await gesture.moveBy(const Offset(50, 0));
        await tester.pump();

        expect(
          reported,
          isEmpty,
          reason: 'Không được gọi callback mỗi khung hình khi đang kéo',
        );
        expect(
          tester.getSize(find.byKey(const Key('left-pane'))).width,
          closeTo(650, 1.0),
        );
        expect(
          tester.getSize(find.byKey(const Key('right-pane'))).width,
          closeTo(350, 1.0),
        );
        expect(
          leftBuilds,
          1,
          reason: 'Kéo thanh chia không được rebuild cây con trái',
        );
        expect(
          rightBuilds,
          1,
          reason: 'Kéo thanh chia không được rebuild cây con phải',
        );

        // Thả tay: gọi onFractionChanged đúng 1 lần
        await gesture.up();
        await tester.pumpAndSettle();

        expect(reported, hasLength(1));
        expect(reported.single, closeTo(0.65, 0.005));
      },
    );

    testWidgets(
      'nhấp đúp thanh chia đưa về defaultLeftFraction tách biệt với initialLeftFraction',
      (tester) async {
        setDesktopSurface(tester);
        final reported = <double>[];

        await tester.pumpWidget(
          wrapApp(
            Center(
              child: SizedBox(
                width: 1010,
                height: 600,
                child: ResizableSplitView(
                  initialLeftFraction: 0.55,
                  defaultLeftFraction: 0.70,
                  minLeftWidth: 200,
                  minRightWidth: 200,
                  dividerWidth: 10,
                  onFractionChanged: reported.add,
                  left: const SizedBox.expand(key: Key('left-pane')),
                  right: const SizedBox.expand(key: Key('right-pane')),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(
          tester.getSize(find.byKey(const Key('left-pane'))).width,
          closeTo(550, 0.5),
        );

        final dividerCenter = tester.getCenter(
          find.byKey(const Key('resizable-split-divider')),
        );
        await tester.tapAt(dividerCenter);
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tapAt(dividerCenter);
        await tester.pumpAndSettle();

        expect(
          tester.getSize(find.byKey(const Key('left-pane'))).width,
          closeTo(700, 0.5),
        );
        expect(
          tester.getSize(find.byKey(const Key('right-pane'))).width,
          closeTo(300, 0.5),
        );
        expect(reported, hasLength(1));
        expect(reported.single, closeTo(0.70, 0.001));
      },
    );

    testWidgets(
      'clamp theo minLeftWidth / minRightWidth khi kéo và tự clamp lại khi cửa sổ đổi cỡ',
      (tester) async {
        setDesktopSurface(tester);
        final reported = <double>[];
        double boxWidth = 1010;
        late StateSetter setBoxState;

        await tester.pumpWidget(
          wrapApp(
            StatefulBuilder(
              builder: (context, setState) {
                setBoxState = setState;
                return Center(
                  child: SizedBox(
                    width: boxWidth,
                    height: 600,
                    child: ResizableSplitView(
                      initialLeftFraction: 0.70,
                      defaultLeftFraction: 0.70,
                      minLeftWidth: 480,
                      minRightWidth: 300,
                      dividerWidth: 10,
                      onFractionChanged: reported.add,
                      left: const SizedBox.expand(key: Key('left-pane')),
                      right: const SizedBox.expand(key: Key('right-pane')),
                    ),
                  ),
                );
              },
            ),
          ),
        );
        await tester.pump();

        final dividerFinder = find.byKey(const Key('resizable-split-divider'));

        // Kéo hết sang phải: vùng phải không nhỏ hơn 300px
        await tester.drag(dividerFinder, const Offset(400, 0));
        await tester.pump();
        expect(
          tester.getSize(find.byKey(const Key('right-pane'))).width,
          closeTo(300, 0.5),
        );
        expect(
          tester.getSize(find.byKey(const Key('left-pane'))).width,
          closeTo(700, 0.5),
        );
        expect(reported.last, closeTo(0.70, 0.005));

        // Kéo hết sang trái: vùng trái không nhỏ hơn 480px
        await tester.drag(dividerFinder, const Offset(-600, 0));
        await tester.pump();
        expect(
          tester.getSize(find.byKey(const Key('left-pane'))).width,
          closeTo(480, 0.5),
        );
        expect(
          tester.getSize(find.byKey(const Key('right-pane'))).width,
          closeTo(520, 0.5),
        );
        expect(reported.last, closeTo(0.48, 0.005));

        // Đưa lên 0.68 (220 - 20 slop = 200px) rồi thu hẹp cửa sổ xuống 850 (available=840 -> maxLeft=540)
        await tester.drag(dividerFinder, const Offset(220, 0));
        await tester.pump();
        expect(
          tester.getSize(find.byKey(const Key('left-pane'))).width,
          closeTo(680, 1.0),
        );

        setBoxState(() => boxWidth = 850);
        await tester.pumpAndSettle();
        expect(
          tester.getSize(find.byKey(const Key('left-pane'))).width,
          closeTo(540, 0.5),
        );
        expect(
          tester.getSize(find.byKey(const Key('right-pane'))).width,
          closeTo(300, 0.5),
        );
      },
    );

    testWidgets(
      'thanh chia có con trỏ resizeColumn, đổi trạng thái khi hover và tôn trọng reduceMotion',
      (tester) async {
        setDesktopSurface(tester);
        await tester.pumpWidget(
          wrapApp(
            const SizedBox(
              width: 1000,
              height: 600,
              child: ResizableSplitView(
                dividerWidth: 4, // nhỏ hơn 8 -> vẫn được nâng tối thiểu lên 8px
                left: SizedBox.expand(),
                right: SizedBox.expand(),
              ),
            ),
            disableAnimations: true,
          ),
        );
        await tester.pump();

        final dividerFinder = find.byKey(const Key('resizable-split-divider'));
        expect(tester.getSize(dividerFinder).width, greaterThanOrEqualTo(8));

        final mouseRegion = tester.widget<MouseRegion>(
          find
              .ancestor(of: dividerFinder, matching: find.byType(MouseRegion))
              .first,
        );
        expect(mouseRegion.cursor, SystemMouseCursors.resizeColumn);

        // Hover vào thanh chia: AnimatedContainer có duration = Duration.zero khi reduceMotion bật
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        addTearDown(mouse.removePointer);
        await mouse.moveTo(tester.getCenter(dividerFinder));
        await tester.pump();

        final animatedLine = tester.widget<AnimatedContainer>(
          find.descendant(
            of: dividerFinder,
            matching: find.byType(AnimatedContainer),
          ),
        );
        expect(animatedLine.duration, Duration.zero);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('DashboardScreen Explore split layout & persistence', () {
    testWidgets(
      'Explore mở mặc định ~70/30, công cụ khác 50/50, kéo lưu tỉ lệ và nhớ lại khi đóng/mở lại, nhấp đúp về 70/30',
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

        // 1. Mở Explore -> tỉ lệ ban đầu ~0.70, chat ở bên phải ~30%
        await tester.tap(find.byKey(const Key('sidebar-tool-explore')));
        await tester.pump();
        await tester.pump();

        final exploreSplit = tester.widget<ResizableSplitView>(
          find.byType(ResizableSplitView),
        );
        expect(exploreSplit.key, const ValueKey('split-explore'));
        expect(exploreSplit.initialLeftFraction, closeTo(0.70, 0.001));
        expect(exploreSplit.defaultLeftFraction, closeTo(0.70, 0.001));
        expect(exploreSplit.minLeftWidth, 480);
        expect(exploreSplit.minRightWidth, 300);

        final splitTotalWidth = tester
            .getSize(find.byType(ResizableSplitView))
            .width;
        final exploreWidth = tester
            .getSize(find.byType(ExplorePanelScreen))
            .width;
        expect(exploreWidth / (splitTotalWidth - 10), closeTo(0.70, 0.02));
        expect(tester.takeException(), isNull);

        // 2. Kéo thanh chia sang trái để đổi tỉ lệ Explore (vd ~0.58)
        final dividerFinder = find.byKey(const Key('resizable-split-divider'));
        await tester.drag(dividerFinder, const Offset(-130, 0));
        await tester.pump();

        final savedAfterDrag = container
            .read(splitLayoutProvider)
            .fractionForKind(SplitToolKind.explore);
        expect(savedAfterDrag, lessThan(0.65));
        expect(savedAfterDrag, greaterThan(0.50));

        // 3. Mở SSH -> dùng tỉ lệ riêng 0.50, không dính tỉ lệ của Explore
        await tester.tap(find.byKey(const Key('sidebar-tool-ssh')));
        await tester.pump();
        await tester.pump();

        final sshSplit = tester.widget<ResizableSplitView>(
          find.byType(ResizableSplitView),
        );
        expect(sshSplit.key, const ValueKey('split-ssh'));
        expect(sshSplit.initialLeftFraction, closeTo(0.50, 0.001));
        expect(sshSplit.defaultLeftFraction, closeTo(0.50, 0.001));
        final sshWidth = tester.getSize(find.byType(SshHostsScreen)).width;
        expect(sshWidth / (splitTotalWidth - 10), closeTo(0.50, 0.02));

        // 4. Đóng panel rồi mở lại Explore -> nhớ đúng tỉ lệ đã kéo
        await tester.tap(find.byTooltip('Đóng'));
        await tester.pump();
        expect(find.byType(ExplorePanelScreen), findsNothing);

        await tester.tap(find.byKey(const Key('sidebar-tool-explore')));
        await tester.pump();
        await tester.pump();

        final reopenedSplit = tester.widget<ResizableSplitView>(
          find.byType(ResizableSplitView),
        );
        expect(
          reopenedSplit.initialLeftFraction,
          closeTo(savedAfterDrag, 0.001),
        );
        final reopenedExploreWidth = tester
            .getSize(find.byType(ExplorePanelScreen))
            .width;
        expect(
          reopenedExploreWidth / (splitTotalWidth - 10),
          closeTo(savedAfterDrag, 0.02),
        );

        // 5. Nhấp đúp thanh chia trong Explore -> quay về 0.70 và lưu lại
        final center = tester.getCenter(dividerFinder);
        await tester.tapAt(center);
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tapAt(center);
        await tester.pumpAndSettle();

        expect(
          container
              .read(splitLayoutProvider)
              .fractionForKind(SplitToolKind.explore),
          closeTo(0.70, 0.005),
        );
        final resetExploreWidth = tester
            .getSize(find.byType(ExplorePanelScreen))
            .width;
        expect(resetExploreWidth / (splitTotalWidth - 10), closeTo(0.70, 0.02));
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        AppDependencies.socket.disconnect();
        await tester.pump(const Duration(seconds: 25));
      },
    );

    testWidgets(
      'vùng dashboard_screen không tràn layout khi chat bị thu hẹp xuống 300px bên cạnh Explore',
      (tester) async {
        // 1160px - sidebar(298px) = 862px; Explore ~552px, divider 10px, chat ~300px
        tester.view.physicalSize = const Size(1160, 800);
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

        await tester.tap(find.byKey(const Key('sidebar-tool-explore')));
        await tester.pump();
        await tester.pump();

        final splitSize = tester.getSize(find.byType(ResizableSplitView));
        final exploreSize = tester.getSize(find.byType(ExplorePanelScreen));
        final chatWidth = splitSize.width - exploreSize.width - 10;
        expect(chatWidth, closeTo(300, 2.0));
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        AppDependencies.socket.disconnect();
        await tester.pump(const Duration(seconds: 25));
      },
    );
  });
}
