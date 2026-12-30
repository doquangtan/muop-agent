import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/connection/presentation/linux_uinput_install_card.dart';

Widget _wrapCard(Widget child, {bool disableAnimations = false}) {
  return MaterialApp(
    theme: buildAppTheme(
      brightness: Brightness.dark,
      seedColor: const Color(0xFF4C8DFF),
    ),
    home: MediaQuery(
      data: MediaQueryData(disableAnimations: disableAnimations),
      child: Scaffold(body: Padding(padding: const EdgeInsets.all(16), child: child)),
    ),
  );
}

void main() {
  group('LinuxUinputInstallCard', () {
    testWidgets(
      'chuyển trạng thái từ đang kiểm tra -> cần cập nhật -> bấm Chạy hiện bận ngay, gọi terminal và đối soát GET sau khi đóng',
      (tester) async {
        final firstLoad = Completer<LinuxUinputStatus>();
        final runCompleter = Completer<void>();
        var fetchCount = 0;
        String? ranAddress;
        String? ranCommand;

        Future<LinuxUinputStatus> fetcher(String address) async {
          fetchCount++;
          if (fetchCount == 1) return firstLoad.future;
          return const LinuxUinputStatus(
            supported: true,
            state: 'ready',
            socketPath: '/run/muop-wake-1000.sock',
            installCommand: 'bash /srv/muop-agent/packaging/gnome-wake/install.sh',
          );
        }

        await tester.pumpWidget(
          _wrapCard(
            LinuxUinputInstallCard(
              serverAddress: 'localhost',
              isConnected: true,
              statusFetcher: fetcher,
              onRunCommand: (context, address, command) {
                ranAddress = address;
                ranCommand = command;
                return runCompleter.future;
              },
            ),
          ),
        );

        // Đang kiểm tra ban đầu: khóa nút Chạy, hiện spinner
        expect(find.text('Đang kiểm tra…'), findsOneWidget);
        expect(find.byType(ThrottledSpinner), findsOneWidget);
        final runBtn = find.byKey(const Key('linux-uinput-run-btn'));
        expect(tester.widget<ButtonStyleButton>(runBtn).onPressed, isNull);

        // Server trả về bản cũ (outdated)
        firstLoad.complete(
          const LinuxUinputStatus(
            supported: true,
            state: 'outdated',
            socketPath: '/run/muop-wake-1000.sock',
            installCommand: 'bash /srv/muop-agent/packaging/gnome-wake/install.sh',
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Cần cập nhật'), findsOneWidget);
        expect(
          find.text('bash /srv/muop-agent/packaging/gnome-wake/install.sh'),
          findsOneWidget,
        );
        expect(find.text('Chạy'), findsOneWidget);
        expect(tester.widget<ButtonStyleButton>(runBtn).onPressed, isNotNull);

        // Bấm Chạy: phản hồi bận ngay trong 1 khung hình và khóa nút chống bấm đúp
        await tester.tap(runBtn);
        await tester.pump();
        expect(find.text('Đang mở terminal…'), findsOneWidget);
        expect(tester.widget<ButtonStyleButton>(runBtn).onPressed, isNull);
        expect(ranAddress, 'localhost');
        expect(
          ranCommand,
          'bash /srv/muop-agent/packaging/gnome-wake/install.sh',
        );

        // Đóng terminal: đối soát lại GET /api/screen/uinput-status -> chuyển sang Đã cài và ẩn hộp lệnh bash
        runCompleter.complete();
        await tester.pumpAndSettle();

        expect(fetchCount, 2);
        expect(find.text('Đã cài'), findsOneWidget);
        expect(
          find.byKey(const Key('linux-uinput-command-text')),
          findsNothing,
        );
        expect(find.byKey(const Key('linux-uinput-run-btn')), findsNothing);
      },
    );

    testWidgets(
      'lỗi tải hoặc lỗi mở terminal không kẹt trạng thái bận và hiện lỗi tiếng Việt',
      (tester) async {
        var fetchCalls = 0;
        await tester.pumpWidget(
          _wrapCard(
            LinuxUinputInstallCard(
              serverAddress: 'localhost',
              isConnected: true,
              statusFetcher: (_) async {
                fetchCalls++;
                if (fetchCalls == 1) {
                  return const LinuxUinputStatus(
                    supported: true,
                    state: 'not_installed',
                    installCommand: 'muop-agent-server install-uinput',
                  );
                }
                throw StateError('Mất kết nối máy chủ.');
              },
              onRunCommand: (_, _, _) async {
                throw StateError('Server chưa có máy "Máy này"');
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Chưa cài'), findsOneWidget);
        final runBtn = find.byKey(const Key('linux-uinput-run-btn'));
        await tester.tap(runBtn);
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('linux-uinput-error')), findsOneWidget);
        expect(find.text('Server chưa có máy "Máy này"'), findsOneWidget);
        expect(tester.widget<ButtonStyleButton>(runBtn).onPressed, isNotNull);
      },
    );

    testWidgets(
      'máy Linux chưa kết nối vẫn hiện lệnh và nút Sao chép, khóa nút Chạy',
      (tester) async {
        String? copied;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
              if (call.method == 'Clipboard.setData') {
                copied = (call.arguments as Map?)?['text'] as String?;
              }
              return null;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(SystemChannels.platform, null);
        });

        var fetchCount = 0;
        await tester.pumpWidget(
          _wrapCard(
            LinuxUinputInstallCard(
              serverAddress: '192.168.1.99',
              isConnected: false,
              statusFetcher: (_) async {
                fetchCount++;
                return const LinuxUinputStatus(
                  supported: true,
                  state: 'not_installed',
                );
              },
            ),
            disableAnimations: true,
          ),
        );
        await tester.pump();

        expect(fetchCount, 0);
        expect(find.text('Chưa kết nối'), findsOneWidget);
        expect(find.text(kLinuxUinputInstallFallbackCommand), findsOneWidget);
        expect(
          tester
              .widget<ButtonStyleButton>(
                find.byKey(const Key('linux-uinput-run-btn')),
              )
              .onPressed,
          isNull,
        );

        await tester.tap(find.byKey(const Key('linux-uinput-copy-btn')));
        await tester.pump();
        expect(copied, kLinuxUinputInstallFallbackCommand);
        expect(find.text('Đã chép'), findsOneWidget);
      },
    );

    testWidgets('ẩn hoàn toàn khi máy chủ không hỗ trợ (macOS)', (tester) async {
      await tester.pumpWidget(
        _wrapCard(
          LinuxUinputInstallCard(
            serverAddress: '192.168.31.149',
            isConnected: true,
            statusFetcher: (_) async => const LinuxUinputStatus(
              supported: false,
              state: 'unsupported',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('linux-uinput-install-card')), findsNothing);
    });
  });
}
