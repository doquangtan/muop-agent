import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/connection/domain/connection_repository.dart';
import 'package:muop_agent/features/connection/domain/saved_servers.dart';
import 'package:muop_agent/features/connection/presentation/wake_server_button.dart';

Widget _wrapTestApp(Widget child, {bool disableAnimations = false}) {
  return MaterialApp(
    theme: ThemeData.dark().copyWith(extensions: const [AppStatusColors.dark]),
    home: MediaQuery(
      data: MediaQueryData(disableAnimations: disableAnimations),
      child: Scaffold(body: SingleChildScrollView(child: child)),
    ),
  );
}

void main() {
  const sampleServerWithMac = SavedServer(
    address: '192.168.1.50:8787',
    mac: '70:85:c2:3c:f5:1d',
    broadcast: '192.168.1.255',
    wolHint: 'enabled',
    platform: 'linux',
  );

  testWidgets(
    'thiếu MAC hiện thông báo tiếng Việt và không hiện nút Đánh thức',
    (tester) async {
      final socketCtrl = StreamController<bool>.broadcast();
      addTearDown(socketCtrl.close);

      await tester.pumpWidget(
        _wrapTestApp(
          WakeServerButton(
            server: const SavedServer(address: '192.168.1.50:8787'),
            socketConnectionStream: socketCtrl.stream,
            onSendWake: () async =>
                const WakeSendResult(ok: true, path: WakeSendPath.directUdp),
          ),
        ),
      );

      expect(find.byKey(const Key('wake-server-btn')), findsNothing);
      expect(
        find.text(
          'Chưa biết địa chỉ MAC, hãy kết nối máy này một lần khi nó đang bật',
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'bấm Đánh thức hiện nhãn bận ngay trong 1 khung hình và khóa nút chống bấm đúp',
    (tester) async {
      final socketCtrl = StreamController<bool>.broadcast();
      final sendCompleter = Completer<WakeSendResult>();
      var sendCalls = 0;
      addTearDown(() async {
        if (!sendCompleter.isCompleted) {
          sendCompleter.complete(
            const WakeSendResult(ok: false, path: WakeSendPath.unavailable),
          );
        }
        await socketCtrl.close();
      });

      await tester.pumpWidget(
        _wrapTestApp(
          WakeServerButton(
            server: sampleServerWithMac,
            socketConnectionStream: socketCtrl.stream,
            onSendWake: () {
              sendCalls++;
              return sendCompleter.future;
            },
          ),
        ),
      );

      final btnFinder = find.byKey(const Key('wake-server-btn'));
      expect(btnFinder, findsOneWidget);
      expect(find.text('Đánh thức'), findsOneWidget);

      await tester.tap(btnFinder);
      // Chỉ pump 1 khung hình: phải có phản hồi bận ngay trước khi Future trả về.
      await tester.pump();

      expect(sendCalls, 1);
      expect(find.text('Đang gửi tín hiệu đánh thức…'), findsOneWidget);
      expect(find.byType(ThrottledSpinner), findsWidgets);

      final buttonWidget = tester.widget<ButtonStyleButton>(btnFinder);
      expect(buttonWidget.onPressed, isNull);

      // Bấm lần nữa khi đang khóa không được gọi lại onSendWake.
      await tester.tap(btnFinder, warnIfMissed: false);
      await tester.pump();
      expect(sendCalls, 1);

      // Hoàn tất gửi để hủy mọi tài nguyên sạch trước khi kết thúc test.
      sendCompleter.complete(
        const WakeSendResult(
          ok: false,
          path: WakeSendPath.unavailable,
          errorMessage: kWakeNeedRelayOnWebMessage,
        ),
      );
      await tester.pump();
      expect(find.text(kWakeNeedRelayOnWebMessage), findsOneWidget);
      expect(tester.widget<ButtonStyleButton>(btnFinder).onPressed, isNotNull);
    },
  );

  testWidgets(
    'chờ dậy qua sự kiện socket reconnect và hiện Máy đã dậy khi kết nối lại',
    (tester) async {
      final socketCtrl = StreamController<bool>.broadcast();
      var wokeCallbackCalls = 0;
      var waitCallbackCalls = 0;
      addTearDown(socketCtrl.close);

      await tester.pumpWidget(
        _wrapTestApp(
          WakeServerButton(
            server: sampleServerWithMac,
            socketConnectionStream: socketCtrl.stream,
            onSendWake: () async =>
                const WakeSendResult(ok: true, path: WakeSendPath.relayServer),
            onWaitForReconnect: () => waitCallbackCalls++,
            onWokeUp: () => wokeCallbackCalls++,
          ),
        ),
      );

      final btnFinder = find.byKey(const Key('wake-server-btn'));
      await tester.tap(btnFinder);
      await tester.pump();
      await tester.pump();

      expect(waitCallbackCalls, 1);
      expect(find.text('Đang chờ máy dậy…'), findsOneWidget);
      expect(tester.widget<ButtonStyleButton>(btnFinder).onPressed, isNull);

      // Sự kiện false không làm kết thúc chờ
      socketCtrl.add(false);
      await tester.pump();
      expect(find.text('Đang chờ máy dậy…'), findsOneWidget);

      // Máy kết nối lại -> báo 'Máy đã dậy' và gọi đối soát
      socketCtrl.add(true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('Máy đã dậy'), findsOneWidget);
      expect(wokeCallbackCalls, 1);
      expect(tester.widget<ButtonStyleButton>(btnFinder).onPressed, isNotNull);
    },
  );

  testWidgets(
    'hết 90 giây không dậy báo lỗi tiếng Việt, mở khóa nút và hiện hướng dẫn WoL',
    (tester) async {
      final socketCtrl = StreamController<bool>.broadcast();
      addTearDown(socketCtrl.close);

      await tester.pumpWidget(
        _wrapTestApp(
          WakeServerButton(
            server: sampleServerWithMac,
            socketConnectionStream: socketCtrl.stream,
            onSendWake: () async =>
                const WakeSendResult(ok: true, path: WakeSendPath.directUdp),
          ),
        ),
      );

      final btnFinder = find.byKey(const Key('wake-server-btn'));
      await tester.tap(btnFinder);
      await tester.pump();
      await tester.pump();

      expect(find.text('Đang chờ máy dậy…'), findsOneWidget);
      expect(tester.widget<ButtonStyleButton>(btnFinder).onPressed, isNull);

      // Chưa hết 90 giây vẫn đang chờ và nút vẫn bị khóa
      await tester.pump(const Duration(seconds: 89));
      expect(find.text('Đang chờ máy dậy…'), findsOneWidget);
      expect(tester.widget<ButtonStyleButton>(btnFinder).onPressed, isNull);

      // Đủ 90 giây: báo lỗi tiếng Việt nêu nguyên nhân và mở khóa nút
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 200));

      expect(
        find.textContaining('Không thấy máy phản hồi sau 90 giây'),
        findsOneWidget,
      );
      expect(find.textContaining('BIOS'), findsWidgets);
      expect(find.text('Đánh thức'), findsOneWidget);
      expect(tester.widget<ButtonStyleButton>(btnFinder).onPressed, isNotNull);
    },
  );

  testWidgets(
    'hiện danh sách kiểm WoL khi wolHint là disabled/unknown và sao chép được lệnh Linux/macOS',
    (tester) async {
      String? copiedText;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<dynamic, dynamic>;
              copiedText = args['text'] as String?;
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      final socketCtrl = StreamController<bool>.broadcast();
      addTearDown(socketCtrl.close);

      // Kiểm tra máy Linux với wolHint = disabled
      await tester.pumpWidget(
        _wrapTestApp(
          WakeServerButton(
            server: const SavedServer(
              address: '192.168.1.50:8787',
              mac: '70:85:c2:3c:f5:1d',
              wolHint: 'disabled',
              platform: 'linux',
            ),
            socketConnectionStream: socketCtrl.stream,
            onSendWake: () async =>
                const WakeSendResult(ok: true, path: WakeSendPath.directUdp),
          ),
          disableAnimations: true,
        ),
      );

      expect(find.text(kLinuxWolCommand), findsOneWidget);
      expect(find.textContaining('BIOS'), findsOneWidget);

      await tester.tap(find.byKey(const Key('wol-copy-linux-cmd')));
      await tester.pump();
      expect(copiedText, kLinuxWolCommand);
      expect(find.text('Đã sao chép'), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));

      // Kiểm tra máy macOS với wolHint = unknown
      await tester.pumpWidget(
        _wrapTestApp(
          WakeServerButton(
            server: const SavedServer(
              address: '192.168.1.60:8787',
              mac: 'aa:bb:cc:dd:ee:ff',
              wolHint: 'unknown',
              platform: 'macos',
            ),
            socketConnectionStream: socketCtrl.stream,
            onSendWake: () async =>
                const WakeSendResult(ok: true, path: WakeSendPath.directUdp),
          ),
          disableAnimations: true,
        ),
      );

      expect(find.text(kMacOsWolCommand), findsOneWidget);
      await tester.tap(find.byKey(const Key('wol-copy-macos-cmd')));
      await tester.pump();
      expect(copiedText, kMacOsWolCommand);
      await tester.pump(const Duration(seconds: 2));
    },
  );

  testWidgets(
    'WolChecklistCard có nút Chạy giống thẻ Linux uinput: bận ngay, gọi terminal và đối soát sau khi đóng',
    (tester) async {
      final runCompleter = Completer<void>();
      var refreshCalls = 0;
      String? ranAddr;
      String? ranCmd;

      await tester.pumpWidget(
        _wrapTestApp(
          WolChecklistCard(
            wolHint: 'disabled',
            platform: 'linux',
            nicName: 'enp5s0',
            serverAddress: 'localhost',
            isConnected: true,
            onRefreshStatus: () async {
              refreshCalls++;
            },
            onRunCommand: (context, address, command) {
              ranAddr = address;
              ranCmd = command;
              return runCompleter.future;
            },
          ),
        ),
      );

      final expectedCmd = buildLinuxWolCommand(nicName: 'enp5s0');
      expect(find.text(expectedCmd), findsOneWidget);
      expect(expectedCmd, contains('enp5s0'));

      final runBtn = find.byKey(const Key('wol-run-linux-cmd'));
      expect(tester.widget<ButtonStyleButton>(runBtn).onPressed, isNotNull);

      await tester.tap(runBtn);
      await tester.pump();
      expect(find.text('Đang mở terminal…'), findsOneWidget);
      expect(tester.widget<ButtonStyleButton>(runBtn).onPressed, isNull);
      expect(ranAddr, 'localhost');
      expect(ranCmd, expectedCmd);

      runCompleter.complete();
      await tester.pumpAndSettle();
      expect(refreshCalls, 1);
      expect(tester.widget<ButtonStyleButton>(runBtn).onPressed, isNotNull);
    },
  );

  testWidgets(
    'WolChecklistCard khóa nút Chạy khi chưa kết nối và ẩn hộp lệnh khi đã bật',
    (tester) async {
      await tester.pumpWidget(
        _wrapTestApp(
          const WolChecklistCard(
            wolHint: 'unknown',
            platform: 'macos',
            serverAddress: '192.168.31.149',
            isConnected: false,
          ),
          disableAnimations: true,
        ),
      );

      expect(find.text(kMacOsWolCommand), findsOneWidget);
      expect(
        tester
            .widget<ButtonStyleButton>(
              find.byKey(const Key('wol-run-macos-cmd')),
            )
            .onPressed,
        isNull,
      );

      await tester.pumpWidget(
        _wrapTestApp(
          const WolChecklistCard(
            wolHint: 'enabled',
            platform: 'macos',
            serverAddress: '192.168.31.149',
            isConnected: true,
          ),
          disableAnimations: true,
        ),
      );

      expect(find.text('Đã bật'), findsOneWidget);
      expect(find.text(kMacOsWolCommand), findsNothing);
      expect(find.byKey(const Key('wol-run-macos-cmd')), findsNothing);
    },
  );
}
