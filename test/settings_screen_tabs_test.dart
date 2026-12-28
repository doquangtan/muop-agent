import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/state/server_address_provider.dart';
import 'package:muop_agent/core/state/setup_check_provider.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/dashboard/presentation/dashboard_screen.dart';
import 'package:muop_agent/features/settings/presentation/settings_screen.dart';

Widget _wrapSettings(ProviderContainer container, {int initialTab = 0}) {
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF4C8DFF),
        brightness: Brightness.dark,
      ),
      home: SettingsScreen(initialTab: initialTab),
    ),
  );
}

void main() {
  testWidgets('Mở, đóng và mở lại Cài đặt từ thanh bên desktop', (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const address = '127.0.0.1:1';
    final container = ProviderContainer();
    addTearDown(container.dispose);
    addTearDown(AppDependencies.socket.disconnect);
    container.read(serverAddressProvider.notifier).change(address);
    container.read(setupCheckedAddressProvider.notifier).mark(address);

    const seed = Color(0xFF4C8DFF);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: buildAppTheme(seedColor: seed, brightness: Brightness.dark),
          home: DashboardScreenView(
            serverAddress: address,
            isDarkMode: true,
            onToggleTheme: () {},
            seedColor: seed,
            onSeedColorChanged: (_) {},
          ),
        ),
      ),
    );
    await tester.pump();

    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byTooltip('Cài đặt'));
      await tester.pump();
      await tester.pump();
      expect(find.widgetWithText(Tab, 'Máy chủ'), findsOneWidget);
      expect(find.text('Kết nối'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byTooltip('Quay lại'));
      await tester.pump();
      expect(find.byType(SettingsScreen), findsNothing);
    }

    await tester.pumpWidget(const SizedBox.shrink());
    AppDependencies.socket.disconnect();
    await tester.pump(const Duration(seconds: 25));
  });

  for (final addr in [
    'localhost:8787',
    '127.0.0.1:8787',
    'http://[::1]:8787',
  ]) {
    testWidgets('Hiện tab Proxy & Bảo mật khi kết nối $addr', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(serverAddressProvider.notifier).change(addr);

      await tester.pumpWidget(_wrapSettings(container));
      await tester.pump();

      final tabBar = tester.widget<TabBar>(find.byType(TabBar));
      expect(tabBar.tabs.length, 8);
      expect(find.widgetWithText(Tab, 'Proxy & Bảo mật'), findsOneWidget);
      expect(find.widgetWithText(Tab, 'Điều phối model'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  for (final addr in [
    '192.168.1.50:8787',
    'https://agents.muop.vn/proxy',
  ]) {
    testWidgets('Ẩn tab Proxy & Bảo mật khi kết nối $addr', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(serverAddressProvider.notifier).change(addr);

      await tester.pumpWidget(_wrapSettings(container));
      await tester.pump();

      final tabBar = tester.widget<TabBar>(find.byType(TabBar));
      expect(tabBar.tabs.length, 7);
      expect(find.widgetWithText(Tab, 'Proxy & Bảo mật'), findsNothing);
      expect(find.widgetWithText(Tab, 'Điều phối model'), findsOneWidget);
      expect(find.widgetWithText(Tab, 'Máy chủ'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Đổi kết nối qua lại giữa localhost và remote khi đang mở Cài đặt', (
    tester,
  ) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(serverAddressProvider.notifier).change('localhost:8787');

    await tester.pumpWidget(_wrapSettings(container));
    await tester.pump();

    expect(find.widgetWithText(Tab, 'Proxy & Bảo mật'), findsOneWidget);
    expect(tester.widget<TabBar>(find.byType(TabBar)).tabs.length, 8);

    container.read(serverAddressProvider.notifier).change('192.168.1.50:8787');
    await tester.pump();

    expect(find.widgetWithText(Tab, 'Proxy & Bảo mật'), findsNothing);
    expect(tester.widget<TabBar>(find.byType(TabBar)).tabs.length, 7);
    expect(tester.takeException(), isNull);

    container.read(serverAddressProvider.notifier).change('localhost:8787');
    await tester.pump();

    expect(find.widgetWithText(Tab, 'Proxy & Bảo mật'), findsOneWidget);
    expect(tester.widget<TabBar>(find.byType(TabBar)).tabs.length, 8);
    expect(tester.takeException(), isNull);
  });

  testWidgets('initialTab vượt quá số tab khi không phải localhost được kẹp an toàn', (
    tester,
  ) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container
        .read(serverAddressProvider.notifier)
        .change('https://agents.muop.vn/proxy');

    await tester.pumpWidget(_wrapSettings(container, initialTab: 9));
    await tester.pump();

    final tabBar = tester.widget<TabBar>(find.byType(TabBar));
    expect(tabBar.tabs.length, 7);
    expect(tabBar.controller!.index, 6);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Giữ nguyên tab đang xem sau Proxy khi đổi localhost ↔ remote', (
    tester,
  ) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(serverAddressProvider.notifier).change('localhost:8787');

    await tester.pumpWidget(_wrapSettings(container, initialTab: 3));
    await tester.pump();

    var tabBar = tester.widget<TabBar>(find.byType(TabBar));
    expect(tabBar.controller!.index, 3);
    expect((tabBar.tabs[3] as Tab).text, 'LSP');

    container.read(serverAddressProvider.notifier).change('192.168.1.50:8787');
    await tester.pump();

    tabBar = tester.widget<TabBar>(find.byType(TabBar));
    expect(tabBar.controller!.index, 2);
    expect((tabBar.tabs[2] as Tab).text, 'LSP');
    expect(tester.takeException(), isNull);

    container.read(serverAddressProvider.notifier).change('localhost:8787');
    await tester.pump();

    tabBar = tester.widget<TabBar>(find.byType(TabBar));
    expect(tabBar.controller!.index, 3);
    expect((tabBar.tabs[3] as Tab).text, 'LSP');
    expect(tester.takeException(), isNull);
  });
}
