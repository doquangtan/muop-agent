import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/state/server_address_provider.dart';
import 'package:muop_agent/core/state/setup_check_provider.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/dashboard/presentation/dashboard_screen.dart';
import 'package:muop_agent/features/dashboard/presentation/widgets/chat_theme_picker_sheet.dart';
import 'package:muop_agent/features/settings/presentation/settings_screen.dart';

Finder _menu(String id) => find.byKey(Key('settings-menu-$id'));

/// Tiêu đề trên thanh header của GlassScreenScaffold (tránh trùng với chữ trong nội dung trang).
Finder _headerTitle(String text) => find.descendant(
  of: find.byKey(const Key('glass-header-title-pill')),
  matching: find.text(text),
);

/// Chờ hết animation AnimatedSwitcher (180ms) và transition route (300ms) bằng pump thủ công;
/// không dùng pumpAndSettle vì các section Cài đặt có thể có animation lặp.
Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump(const Duration(milliseconds: 400));
}

/// Màn gốc có nút 'Mở cài đặt' để push SettingsScreen như khi mở từ app thật.
/// [disableAnimations] bật giảm chuyển động qua MediaQuery trong builder của MaterialApp.
Widget _wrapWithOpener(
  ProviderContainer container, {
  bool disableAnimations = false,
}) {
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF4C8DFF),
        brightness: Brightness.dark,
      ),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(disableAnimations: disableAnimations),
        child: child!,
      ),
      home: Scaffold(
        body: Center(
          child: Builder(
            builder: (context) => TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const SettingsScreen()),
              ),
              child: const Text('Mở cài đặt'),
            ),
          ),
        ),
      ),
    ),
  );
}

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
  testWidgets('Mở, đóng và mở lại Cài đặt từ thanh bên desktop', (
    tester,
  ) async {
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
      expect(find.byKey(const Key('settings-menu-server')), findsOneWidget);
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
    testWidgets('Hiện mục Proxy & Bảo mật trong sidebar khi kết nối $addr', (
      tester,
    ) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(serverAddressProvider.notifier).change(addr);

      await tester.pumpWidget(_wrapSettings(container));
      await tester.pump();

      expect(find.byType(TabBar), findsNothing);
      expect(find.byKey(const Key('settings-sidebar')), findsOneWidget);
      expect(settingsMenuItems(isLocalhost: true).length, 11);
      expect(_menu('proxy'), findsOneWidget);
      expect(_menu('delegation'), findsOneWidget);
      expect(_menu('voice'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  for (final addr in ['192.168.1.50:8787', 'https://agents.muop.vn/proxy']) {
    testWidgets('Ẩn mục Proxy & Bảo mật khi kết nối $addr', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(serverAddressProvider.notifier).change(addr);

      await tester.pumpWidget(_wrapSettings(container));
      await tester.pump();

      expect(_menu('proxy'), findsNothing);
      expect(_menu('delegation'), findsOneWidget);
      expect(_menu('server'), findsOneWidget);
      expect(find.text('Giao diện & Hình nền'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Chọn mục trong sidebar đổi nội dung tại chỗ', (tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(serverAddressProvider.notifier).change('192.168.1.50:8787');

    await tester.pumpWidget(_wrapSettings(container));
    await tester.pump();
    expect(find.byKey(const ValueKey('settings-page-server')), findsOneWidget);

    await tester.tap(_menu('appearance'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(
      find.byKey(const ValueKey('settings-page-appearance')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('settings-page-server')), findsNothing);
    expect(find.byType(ChatThemePickerSheet), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Đổi kết nối qua lại giữa localhost và remote khi đang mở Cài đặt',
    (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(serverAddressProvider.notifier).change('localhost:8787');

      await tester.pumpWidget(_wrapSettings(container));
      await tester.pump();
      expect(_menu('proxy'), findsOneWidget);

      container
          .read(serverAddressProvider.notifier)
          .change('192.168.1.50:8787');
      await tester.pump();
      expect(_menu('proxy'), findsNothing);

      container.read(serverAddressProvider.notifier).change('localhost:8787');
      await tester.pump();
      expect(_menu('proxy'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('initialTab vượt quá số mục được kẹp về mục cuối', (
    tester,
  ) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container
        .read(serverAddressProvider.notifier)
        .change('https://agents.muop.vn/proxy');

    await tester.pumpWidget(_wrapSettings(container, initialTab: 9));
    await tester.pump();

    expect(
      find.byKey(const ValueKey('settings-page-telegram')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Giữ nguyên mục đang xem khi Proxy ẩn/hiện theo localhost ↔ remote',
    (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(serverAddressProvider.notifier).change('localhost:8787');

      await tester.pumpWidget(_wrapSettings(container));
      await tester.pump();
      await tester.tap(_menu('lsp'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(const ValueKey('settings-page-lsp')), findsOneWidget);

      container
          .read(serverAddressProvider.notifier)
          .change('192.168.1.50:8787');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(const ValueKey('settings-page-lsp')), findsOneWidget);

      container.read(serverAddressProvider.notifier).change('localhost:8787');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(const ValueKey('settings-page-lsp')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Mục đang xem là Proxy rồi chuyển remote thì về mục Máy chủ', (
    tester,
  ) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(serverAddressProvider.notifier).change('localhost:8787');

    await tester.pumpWidget(_wrapSettings(container));
    await tester.pump();
    await tester.tap(_menu('proxy'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    container.read(serverAddressProvider.notifier).change('192.168.1.50:8787');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey('settings-page-server')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Màn rộng 1200x800 hiện sidebar, không có nút Back 2 bước', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(serverAddressProvider.notifier).change('192.168.1.50:8787');

    await tester.pumpWidget(_wrapSettings(container));
    await tester.pump();
    expect(find.byKey(const Key('settings-sidebar')), findsOneWidget);
    expect(find.byKey(const Key('settings-mobile-back-to-menu')), findsNothing);
    expect(find.byKey(const Key('settings-mobile-menu')), findsNothing);
    expect(find.byKey(const ValueKey('settings-page-server')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Màn hẹp: Back header lần 1 về Danh mục, lần 2 thoát về màn trước',
    (tester) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container
          .read(serverAddressProvider.notifier)
          .change('192.168.1.50:8787');

      await tester.pumpWidget(_wrapWithOpener(container));
      await tester.pump();
      await tester.tap(find.text('Mở cài đặt'));
      await _settle(tester);

      // Vào thẳng trang Máy chủ, không có sidebar và nút menu cũ.
      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(
        find.byKey(const ValueKey('settings-page-server')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('settings-sidebar')), findsNothing);
      expect(find.byKey(const Key('settings-menu-button')), findsNothing);
      expect(
        find.byKey(const Key('settings-mobile-back-to-menu')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('settings-mobile-menu')), findsNothing);
      expect(tester.takeException(), isNull);

      // Back lần 1: vẫn mở SettingsScreen, chuyển về Danh mục cài đặt.
      await tester.tap(find.byKey(const Key('settings-mobile-back-to-menu')));
      await _settle(tester);
      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(find.byKey(const Key('settings-mobile-menu')), findsOneWidget);
      expect(_headerTitle('Cài đặt'), findsOneWidget);
      expect(_menu('server'), findsOneWidget);
      expect(_menu('appearance'), findsOneWidget);
      expect(find.byKey(const ValueKey('settings-page-server')), findsNothing);
      expect(
        find.byKey(const Key('settings-mobile-back-to-menu')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);

      // Chọn Giao diện & Hình nền: mở trang chi tiết.
      await tester.tap(_menu('appearance'));
      await _settle(tester);
      expect(find.byKey(const Key('settings-mobile-menu')), findsNothing);
      expect(
        find.byKey(const ValueKey('settings-page-appearance')),
        findsOneWidget,
      );
      expect(_headerTitle('Giao diện & Hình nền'), findsOneWidget);
      expect(find.byType(ChatThemePickerSheet), findsOneWidget);

      // Back về Danh mục, rồi chọn lại đúng mục vừa xem: vẫn mở chi tiết.
      await tester.tap(find.byKey(const Key('settings-mobile-back-to-menu')));
      await _settle(tester);
      expect(find.byKey(const Key('settings-mobile-menu')), findsOneWidget);
      await tester.tap(_menu('appearance'));
      await _settle(tester);
      expect(
        find.byKey(const ValueKey('settings-page-appearance')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('settings-mobile-menu')), findsNothing);
      expect(tester.takeException(), isNull);

      // Back về Danh mục, rồi Back lần 2 (BackButton mặc định) thoát về màn trước.
      await tester.tap(find.byKey(const Key('settings-mobile-back-to-menu')));
      await _settle(tester);
      expect(find.byKey(const Key('settings-mobile-menu')), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await _settle(tester);
      expect(find.byType(SettingsScreen), findsNothing);
      expect(find.text('Mở cài đặt'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Màn hẹp: nút Back hệ thống (maybePop) lần 1 về Danh mục, lần 2 pop',
    (tester) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container
          .read(serverAddressProvider.notifier)
          .change('192.168.1.50:8787');

      await tester.pumpWidget(_wrapWithOpener(container));
      await tester.pump();
      await tester.tap(find.text('Mở cài đặt'));
      await _settle(tester);
      expect(find.byKey(const Key('settings-mobile-menu')), findsNothing);

      final context = tester.element(find.byType(SettingsScreen));

      // Lần 1 khi đang ở trang chi tiết: PopScope chặn pop, chuyển về Danh mục.
      await Navigator.of(context).maybePop();
      await _settle(tester);
      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(find.byKey(const Key('settings-mobile-menu')), findsOneWidget);
      expect(_headerTitle('Cài đặt'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Lần 2 khi đang ở Danh mục: cho phép pop về màn hình trước.
      await Navigator.of(context).maybePop();
      await _settle(tester);
      expect(find.byType(SettingsScreen), findsNothing);
      expect(find.text('Mở cài đặt'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Màn hẹp: chuyển chi tiết ↔ danh mục với disableAnimations không lỗi',
    (tester) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container
          .read(serverAddressProvider.notifier)
          .change('192.168.1.50:8787');

      await tester.pumpWidget(
        _wrapWithOpener(container, disableAnimations: true),
      );
      await tester.pump();
      await tester.tap(find.text('Mở cài đặt'));
      await _settle(tester);
      expect(
        find.byKey(const Key('settings-mobile-back-to-menu')),
        findsOneWidget,
      );

      // Với reduce motion, đổi trạng thái hiện ngay (không chờ animation).
      await tester.tap(find.byKey(const Key('settings-mobile-back-to-menu')));
      await tester.pump();
      expect(find.byKey(const Key('settings-mobile-menu')), findsOneWidget);

      await tester.tap(_menu('appearance'));
      await tester.pump();
      expect(
        find.byKey(const ValueKey('settings-page-appearance')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('settings-mobile-back-to-menu')));
      await tester.pump();
      expect(find.byKey(const Key('settings-mobile-menu')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
