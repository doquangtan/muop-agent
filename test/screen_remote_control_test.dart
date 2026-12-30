import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/state/server_address_provider.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/desktop/domain/desktop_entities.dart';
import 'package:muop_agent/features/screen/domain/remote_host_check.dart';
import 'package:muop_agent/features/screen/domain/remote_key_map.dart';
import 'package:muop_agent/features/screen/domain/screen_entities.dart';
import 'package:muop_agent/features/screen/domain/screen_repository.dart';
import 'package:muop_agent/features/screen/presentation/screen_stream_screen.dart';
import 'package:muop_agent/features/screen/presentation/tile_canvas_controller.dart';

/// Ảnh PNG 1x1 hợp lệ cho Image.memory trong widget test (kích thước tối giản)
final Uint8List _validTinyPng = Uint8List.fromList([
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
  0x00,
  0x00,
  0x00,
  0x0D,
  0x49,
  0x48,
  0x44,
  0x52,
  0x00,
  0x00,
  0x00,
  0x01,
  0x00,
  0x00,
  0x00,
  0x01,
  0x08,
  0x02,
  0x00,
  0x00,
  0x00,
  0x90,
  0x77,
  0x53,
  0xDE,
  0x00,
  0x00,
  0x00,
  0x0C,
  0x49,
  0x44,
  0x41,
  0x54,
  0x08,
  0xD7,
  0x63,
  0xF8,
  0xCF,
  0xC0,
  0x00,
  0x00,
  0x03,
  0x01,
  0x01,
  0x00,
  0x18,
  0xDD,
  0x8D,
  0xB0,
  0x00,
  0x00,
  0x00,
  0x00,
  0x49,
  0x45,
  0x4E,
  0x44,
  0xAE,
  0x42,
  0x60,
  0x82,
]);

class _FakeScreenRepository implements ScreenRepository {
  _FakeScreenRepository({
    ScreenStatus initialStatus = const ScreenStatus(),
    this.localIps = const ['127.0.0.1', '192.168.1.50'],
    bool? initialRemote,
    this.onEnableControl,
    this.onSelectScreen,
    this.onStopScreen,
    this.onFetchWindows,
    this.onSelectWindow,
  }) : _current = initialStatus,
       _isRemote = initialRemote;

  ScreenStatus _current;
  final bool? _isRemote;
  final List<String> localIps;
  final Future<ScreenStatus> Function()? onEnableControl;
  final Future<ScreenStatus> Function(int index)? onSelectScreen;
  final Future<ScreenStatus> Function()? onStopScreen;
  final Future<ScreenWindowList> Function()? onFetchWindows;
  final Future<ScreenStatus> Function(int id)? onSelectWindow;

  final List<Map<String, dynamic>> sentInputs = [];
  int refreshCalls = 0;

  final StreamController<ScreenStatus> _statusCtrl =
      StreamController<ScreenStatus>.broadcast();
  final StreamController<bool> _remoteCtrl = StreamController<bool>.broadcast();
  final StreamController<ScreenFrame> _frameCtrl =
      StreamController<ScreenFrame>.broadcast();
  final StreamController<ScreenTileUpdate> _tileCtrl =
      StreamController<ScreenTileUpdate>.broadcast();

  void pushStatus(ScreenStatus status) {
    _current = status;
    _statusCtrl.add(status);
  }

  void pushFrame(Uint8List bytes, {int seq = 1}) {
    _frameCtrl.add(ScreenFrame(seq: seq, jpeg: bytes));
    _tileCtrl.add(
      ScreenTileUpdate(
        seq: seq,
        width: _current.width,
        height: _current.height,
        isFull: true,
        tiles: [
          ScreenTile(
            x: 0,
            y: 0,
            width: _current.width,
            height: _current.height,
            jpeg: bytes,
          ),
        ],
      ),
    );
  }

  void pushDeltaTile(Uint8List bytes, {int seq = 2, int x = 128, int y = 128}) {
    _tileCtrl.add(
      ScreenTileUpdate(
        seq: seq,
        width: _current.width,
        height: _current.height,
        isFull: false,
        tiles: [ScreenTile(x: x, y: y, width: 128, height: 128, jpeg: bytes)],
      ),
    );
  }

  void dispose() {
    if (!_statusCtrl.isClosed) _statusCtrl.close();
    if (!_remoteCtrl.isClosed) _remoteCtrl.close();
    if (!_frameCtrl.isClosed) _frameCtrl.close();
    if (!_tileCtrl.isClosed) _tileCtrl.close();
  }

  @override
  ScreenStatus get current => _current;

  @override
  Stream<ScreenStatus> get statusStream => _statusCtrl.stream;

  @override
  bool? get isRemoteClient => _isRemote;

  @override
  Stream<bool> get remoteClientStream => _remoteCtrl.stream;

  @override
  void refresh() {
    refreshCalls++;
  }

  @override
  Future<List<String>> localIpAddresses() async => localIps;

  @override
  Stream<ScreenFrame> watchFrames() => _frameCtrl.stream;

  @override
  Stream<ScreenTileUpdate> watchTileStream() => _tileCtrl.stream;

  @override
  void sendInput(RemoteInputEvent event) {
    sentInputs.add(event.toJson());
  }

  @override
  Future<PointerAuthResult> authorizePointer({String reason = ''}) async =>
      const PointerAuthResult(ok: true, policy: PointerPolicy.allow);

  @override
  Stream<PointerBlockedEvent> get inputBlockedStream => const Stream.empty();

  @override
  Future<ScreenStatus> enableControl() async {
    final handler = onEnableControl;
    if (handler != null) {
      final next = await handler();
      pushStatus(next);
      return next;
    }
    return _current;
  }

  @override
  Future<ScreenStatus> selectScreen(int index) async {
    final handler = onSelectScreen;
    if (handler != null) {
      final next = await handler(index);
      pushStatus(next);
      return next;
    }
    return _current;
  }

  @override
  Future<ScreenWindowList> fetchWindows() async {
    final handler = onFetchWindows;
    if (handler != null) return handler();
    return const ScreenWindowList(ok: true);
  }

  @override
  Future<ScreenStatus> selectWindow(int id) async {
    final handler = onSelectWindow;
    if (handler != null) {
      final next = await handler(id);
      pushStatus(next);
      return next;
    }
    return _current;
  }

  @override
  Future<ScreenStatus> stopScreen() async {
    final handler = onStopScreen;
    if (handler != null) {
      final next = await handler();
      pushStatus(next);
      return next;
    }
    return _current;
  }

  @override
  Future<ScreenStatus> fetchStatus() async {
    return _current;
  }

  @override
  String viewerUrl(String serverViewerUrl) => serverViewerUrl;
}

Future<void> _tapScrollable(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(
    finder,
    120,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
}

Widget _wrapApp(ProviderContainer container, _FakeScreenRepository repo) {
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      theme: buildAppTheme(
        brightness: Brightness.dark,
        seedColor: const Color(0xFF4C8DFF),
      ),
      home: ScreenStreamScreen(repository: repo),
    ),
  );
}

void main() {
  group('remote_host_check', () {
    const locals = ['127.0.0.1', '::1', '192.168.1.50', '10.0.0.5'];

    test('chặn localhost, loopback và chính IP LAN của máy hiện tại', () {
      expect(isLocalHostAddress('localhost:8787', locals), isTrue);
      expect(isLocalHostAddress('http://127.0.0.1:8787', locals), isTrue);
      expect(isLocalHostAddress('http://[::1]:8787', locals), isTrue);
      expect(isLocalHostAddress('192.168.1.50:8787', locals), isTrue);
      expect(isLocalHostAddress('http://10.0.0.5:8787', locals), isTrue);
      expect(isLocalHostAddress('', locals), isTrue);
    });

    test('cho phép IP thiết bị khác không trùng máy hiện tại', () {
      expect(isLocalHostAddress('192.168.1.99:8787', locals), isFalse);
      expect(
        canUseRemoteControl(
          serverAddress: '192.168.1.99:8787',
          localIps: locals,
          serverReportsRemote: true,
        ),
        isTrue,
      );
    });

    test(
      'tôn trọng xác nhận từ server (chặn cả trên Web mở cùng máy qua IP LAN)',
      () {
        expect(
          canUseRemoteControl(
            serverAddress: '192.168.1.50:8787',
            localIps: const [],
            serverReportsRemote: false,
          ),
          isFalse,
        );
        expect(
          canUseRemoteControl(
            serverAddress: '192.168.1.99:8787',
            localIps: const [],
            serverReportsRemote: true,
          ),
          isTrue,
        );
      },
    );
  });

  group('remote_key_map và parseJpegDimensions', () {
    test('ánh xạ phím phổ biến sang chuẩn W3C khớp server', () {
      expect(
        remoteKeyName(PhysicalKeyboardKey.enter, LogicalKeyboardKey.enter),
        'Enter',
      );
      expect(
        remoteKeyName(PhysicalKeyboardKey.keyC, LogicalKeyboardKey.keyC),
        'KeyC',
      );
      expect(
        remoteKeyName(
          PhysicalKeyboardKey.controlLeft,
          LogicalKeyboardKey.controlLeft,
        ),
        'ControlLeft',
      );
      expect(
        remoteKeyName(PhysicalKeyboardKey.arrowUp, LogicalKeyboardKey.arrowUp),
        'ArrowUp',
      );
    });

    test('đọc kích thước từ khung JPEG SOF0', () {
      final jpeg = Uint8List.fromList([
        0xFF,
        0xD8,
        0xFF,
        0xE0,
        0x00,
        0x04,
        0x4A,
        0x46,
        0xFF,
        0xC0,
        0x00,
        0x0B,
        0x08,
        0x02,
        0xD0,
        0x05,
        0x00,
        0x01,
        0x01,
        0x11,
        0x00,
        0xFF,
        0xD9,
      ]);
      expect(parseJpegDimensions(jpeg), (width: 1280, height: 720));
    });
  });

  group('ScreenStreamScreen remote control widget tests', () {
    testWidgets(
      'kết nối máy hiện tại (localhost hoặc trùng IP LAN): khoá hoàn toàn remote control',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container
            .read(serverAddressProvider.notifier)
            .change('192.168.1.50:8787');

        final repo = _FakeScreenRepository(
          initialStatus: const ScreenStatus(
            streaming: true,
            width: 1280,
            height: 720,
            controlAvailable: true,
          ),
          localIps: const ['127.0.0.1', '192.168.1.50'],
        );
        addTearDown(repo.dispose);

        await tester.pumpWidget(_wrapApp(container, repo));
        await tester.pump();
        repo.pushFrame(_validTinyPng);
        await tester.pump();

        expect(
          find.textContaining('Đang kết nối máy hiện tại'),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('remote-control-toggle-btn')),
          findsNothing,
        );
        expect(find.byKey(const Key('screen-unlock-btn')), findsNothing);
        expect(
          find.byKey(const Key('remote-control-pointer-surface')),
          findsNothing,
        );
        expect(repo.sentInputs, isEmpty);
      },
    );

    testWidgets(
      'kết nối thiết bị khác: bật điều khiển, gửi chuột/bàn phím và nhả phím khi tắt',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container
            .read(serverAddressProvider.notifier)
            .change('192.168.1.99:8787');

        final repo = _FakeScreenRepository(
          initialStatus: const ScreenStatus(
            streaming: true,
            width: 1280,
            height: 720,
            controlAvailable: true,
          ),
          localIps: const ['127.0.0.1', '192.168.1.50'],
          initialRemote: true,
        );
        addTearDown(repo.dispose);

        await tester.pumpWidget(_wrapApp(container, repo));
        await tester.pump();
        repo.pushFrame(_validTinyPng);
        // Đợi decode ui.Image hoàn tất trước khi kiểm tra bề mặt CustomPaint
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pump();

        // Nút bật điều khiển xuất hiện khi kết nối sang máy khác
        final toggleBtn = find.byKey(const Key('remote-control-toggle-btn'));
        await _tapScrollable(tester, toggleBtn);
        await tester.pumpAndSettle();

        await tester.scrollUntilVisible(
          find.byKey(const Key('remote-tile-custom-paint')),
          -120,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.ensureVisible(
          find.byKey(const Key('remote-tile-custom-paint')),
        );
        await tester.pump();

        // Hồi quy lỗi đen màn hình: bật Remote Control xong vẫn giữ nguyên ảnh nền và nhận delta tile
        final paintFinder = find.byKey(const Key('remote-tile-custom-paint'));
        expect(paintFinder, findsOneWidget);
        final painter =
            tester.widget<CustomPaint>(paintFinder).painter!
                as TileCanvasPainter;
        expect(painter.controller.hasImage, isTrue);

        repo.pushDeltaTile(_validTinyPng, seq: 2, x: 128, y: 128);
        // 2 bước async native (instantiateImageCodec -> getNextFrame) cần xen kẽ pump và runAsync trong testWidgets
        for (var i = 0; i < 3; i++) {
          await tester.pump();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
        }
        await tester.pump();
        expect(painter.controller.hasImage, isTrue);
        expect(painter.controller.tiles.length, 1);
        // Nhãn FPS hiển thị ở góc trên bên phải với số khung thực tế > 0
        expect(find.byKey(const Key('screen-fps-badge')), findsOneWidget);
        expect(painter.controller.fpsNotifier.value, greaterThanOrEqualTo(1));

        // Bề mặt bắt chuột đã kích hoạt
        final surface = find.byKey(const Key('remote-control-pointer-surface'));
        expect(surface, findsOneWidget);

        // Giả lập bấm chuột trái ở chính giữa màn hình
        final center = tester.getCenter(surface);
        final gesture = await tester.startGesture(
          center,
          kind: PointerDeviceKind.mouse,
          buttons: kPrimaryMouseButton,
        );
        await tester.pump();
        await gesture.up();
        await tester.pump();

        expect(
          repo.sentInputs.where((e) => e['type'] == 'mouse_down').length,
          1,
        );
        expect(repo.sentInputs.where((e) => e['type'] == 'mouse_up').length, 1);
        final downEvent = repo.sentInputs.firstWhere(
          (e) => e['type'] == 'mouse_down',
        );
        expect(downEvent['button'], 'left');
        expect((downEvent['x'] as double), closeTo(0.5, 0.05));
        expect((downEvent['y'] as double), closeTo(0.5, 0.05));

        // Mở thanh bàn phím, gửi văn bản tiếng Việt và phím Esc
        final kbToggle = find.byKey(const Key('remote-keyboard-toggle-btn'));
        await tester.ensureVisible(kbToggle);
        await tester.tap(kbToggle);
        await tester.pumpAndSettle();

        final textField = find.byKey(const Key('remote-keyboard-text-field'));
        await tester.ensureVisible(textField);
        await tester.enterText(textField, 'Xin chào');
        final sendBtn = find.byKey(const Key('remote-keyboard-send-btn'));
        await tester.ensureVisible(sendBtn);
        await tester.tap(sendBtn);
        await tester.pump();

        expect(
          repo.sentInputs.any(
            (e) => e['type'] == 'text' && e['text'] == 'Xin chào',
          ),
          isTrue,
        );

        final escBtn = find.byKey(const Key('remote-key-Escape'));
        await tester.ensureVisible(escBtn);
        await tester.tap(escBtn);
        await tester.pump();
        expect(
          repo.sentInputs.any(
            (e) => e['type'] == 'key_down' && e['key'] == 'Escape',
          ),
          isTrue,
        );
        expect(
          repo.sentInputs.any(
            (e) => e['type'] == 'key_up' && e['key'] == 'Escape',
          ),
          isTrue,
        );

        // Tắt điều khiển phải gửi release_all để không kẹt phím
        await tester.ensureVisible(toggleBtn);
        await tester.tap(toggleBtn);
        await tester.pumpAndSettle();
        expect(repo.sentInputs.any((e) => e['type'] == 'release_all'), isTrue);
      },
    );

    testWidgets(
      'chưa có quyền điều khiển: bấm xin quyền hiện bận ngay, rồi chuyển trạng thái khi server xác nhận',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container
            .read(serverAddressProvider.notifier)
            .change('192.168.1.99:8787');

        final completer = Completer<ScreenStatus>();
        final repo = _FakeScreenRepository(
          initialStatus: const ScreenStatus(
            streaming: true,
            width: 1280,
            height: 720,
            controlAvailable: false,
            controlError: 'Chưa cấp quyền điều khiển trên máy chủ.',
          ),
          localIps: const ['127.0.0.1', '192.168.1.50'],
          initialRemote: true,
          onEnableControl: () => completer.future,
        );
        addTearDown(repo.dispose);

        await tester.pumpWidget(_wrapApp(container, repo));
        await tester.pump();

        final enableBtn = find.byKey(const Key('remote-enable-control-btn'));

        // Quy tắc 00.1: bấm xong phản hồi bận ngay trước khi server trả lời
        await _tapScrollable(tester, enableBtn);
        await tester.pump();
        expect(find.text('Đang yêu cầu quyền điều khiển…'), findsOneWidget);

        // Server xác nhận cấp quyền -> chuyển trạng thái tại chỗ sang sẵn sàng điều khiển
        completer.complete(
          const ScreenStatus(
            streaming: true,
            width: 1280,
            height: 720,
            controlAvailable: true,
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('remote-control-toggle-btn')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('remote-enable-control-btn')),
          findsNothing,
        );
      },
    );

    testWidgets(
      'xin quyền bị lỗi: tắt trạng thái bận và hiển thị thông báo tiếng Việt rõ ràng',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container
            .read(serverAddressProvider.notifier)
            .change('192.168.1.99:8787');

        final repo = _FakeScreenRepository(
          initialStatus: const ScreenStatus(
            streaming: true,
            width: 1280,
            height: 720,
            controlAvailable: false,
          ),
          localIps: const ['127.0.0.1', '192.168.1.50'],
          initialRemote: true,
          onEnableControl: () async =>
              throw StateError('Người dùng đã hủy hộp thoại cấp quyền.'),
        );
        addTearDown(repo.dispose);

        await tester.pumpWidget(_wrapApp(container, repo));
        await tester.pump();

        await _tapScrollable(
          tester,
          find.byKey(const Key('remote-enable-control-btn')),
        );
        await tester.pumpAndSettle();

        expect(
          find.text('Người dùng đã hủy hộp thoại cấp quyền.'),
          findsOneWidget,
        );
        expect(find.text('Bật quyền điều khiển từ xa'), findsOneWidget);
      },
    );

    testWidgets(
      'đổi địa chỉ server từ máy khác về localhost: tự tắt điều khiển và nhả phím',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container
            .read(serverAddressProvider.notifier)
            .change('192.168.1.99:8787');

        final repo = _FakeScreenRepository(
          initialStatus: const ScreenStatus(
            streaming: true,
            width: 1280,
            height: 720,
            controlAvailable: true,
          ),
          localIps: const ['127.0.0.1', '192.168.1.50'],
          initialRemote: true,
        );
        addTearDown(repo.dispose);

        await tester.pumpWidget(_wrapApp(container, repo));
        await tester.pump();

        await _tapScrollable(
          tester,
          find.byKey(const Key('remote-control-toggle-btn')),
        );
        await tester.pumpAndSettle();
        expect(find.byTooltip('Đang điều khiển (Bấm để tắt)'), findsOneWidget);

        // Chuyển sang máy hiện tại -> tự nhả phím và ẩn nút điều khiển
        container.read(serverAddressProvider.notifier).change('localhost:8787');
        await tester.pumpAndSettle();

        expect(repo.sentInputs.any((e) => e['type'] == 'release_all'), isTrue);
        expect(
          find.textContaining('Đang kết nối máy hiện tại'),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('remote-control-toggle-btn')),
          findsNothing,
        );
        expect(find.byKey(const Key('screen-unlock-btn')), findsNothing);
      },
    );
  });

  group('Banner nút và khung live mở rộng', () {
    ProviderContainer newContainer() {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container
          .read(serverAddressProvider.notifier)
          .change('192.168.1.99:8787');
      return container;
    }

    _FakeScreenRepository liveRepo() => _FakeScreenRepository(
      initialRemote: true,
      initialStatus: const ScreenStatus(
        streaming: true,
        controlAvailable: true,
        screenLocked: true,
        width: 1280,
        height: 720,
        viewerUrl: 'http://192.168.1.99:8788/',
        screens: [
          ScreenDisplayInfo(
            index: 0,
            name: 'Màn hình #1',
            width: 1280,
            height: 720,
            active: true,
          ),
        ],
      ),
    );

    testWidgets(
      'mọi nút nằm trên banner phía trên, khung live chiếm phần còn lại',
      (tester) async {
        final repo = liveRepo();
        addTearDown(repo.dispose);
        await tester.pumpWidget(_wrapApp(newContainer(), repo));
        await tester.pumpAndSettle();

        final banner = tester.getRect(
          find.byKey(const Key('screen-display-selector')),
        );
        final live = tester.getRect(find.byKey(const Key('screen-live-area')));
        // Banner nằm trên khung live, và khung live lớn hơn phần lớn vùng nội dung
        expect(banner.bottom, lessThanOrEqualTo(live.top + 1));
        expect(live.height, greaterThan(300));
        for (final key in const [
          'screen-window-picker',
          'screen-unlock-btn',
          'remote-control-toggle-btn',
          'screen-hybrid-toggle-chip',
          'screen-zoom-btn',
          'screen-more-menu',
        ]) {
          final r = tester.getRect(find.byKey(Key(key)));
          expect(
            r.bottom,
            lessThanOrEqualTo(live.top + 1),
            reason: '$key phải nằm trên khung live',
          );
        }
      },
    );

    testWidgets(
      'banner chỉ có icon (tooltip giữ chữ) và gọn trong một hàng ở màn rộng',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final repo = liveRepo();
        addTearDown(repo.dispose);
        await tester.pumpWidget(_wrapApp(newContainer(), repo));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('remote-control-toggle-btn')));
        await tester.pumpAndSettle();

        final banner = find.byKey(const Key('screen-display-selector'));
        // Không còn nút chữ trên banner
        for (final type in [FilledButton, OutlinedButton, FilterChip]) {
          expect(
            find.descendant(of: banner, matching: find.byType(type)),
            findsNothing,
            reason: 'banner không được có $type',
          );
        }
        // Mọi nút icon đều có tooltip
        for (final tip in const [
          'Chọn cửa sổ để quay riêng',
          'Nhập mã mở khóa màn hình',
          'Đang điều khiển (Bấm để tắt)',
          'Bàn phím',
          'Chạm kế tiếp là chuột phải',
          'Phóng to',
        ]) {
          expect(find.byTooltip(tip), findsOneWidget, reason: tip);
        }
        // Gọn: một hàng
        expect(tester.getSize(banner).height, lessThan(56));
        // Nhãn nguồn + icon tivi căn trái; các icon điều khiển căn phải
        final bannerRect = tester.getRect(banner);
        final tvRect = tester.getRect(
          find
              .descendant(
                of: banner,
                matching: find.byIcon(Icons.monitor_rounded),
              )
              .first,
        );
        expect(tvRect.center.dx, lessThan(bannerRect.center.dx));
        final zoomRect = tester.getRect(
          find.byKey(const Key('screen-zoom-btn')),
        );
        expect(zoomRect.center.dx, greaterThan(bannerRect.center.dx));
      },
    );

    testWidgets(
      'bật Không chiếm chuột mở bảng dưới banner mà khung live vẫn còn chỗ',
      (tester) async {
        final repo = liveRepo();
        addTearDown(repo.dispose);
        await tester.pumpWidget(_wrapApp(newContainer(), repo));
        await tester.pumpAndSettle();
        final before = tester
            .getSize(find.byKey(const Key('screen-live-area')))
            .height;

        await tester.tap(find.byKey(const Key('screen-hybrid-toggle-chip')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('screen-hybrid-toggle-bar')),
          findsOneWidget,
        );
        final after = tester
            .getSize(find.byKey(const Key('screen-live-area')))
            .height;
        expect(after, lessThan(before));
        expect(after, greaterThan(150));
      },
    );

    testWidgets(
      'điều khiển bật thì có Bàn phím và Chuột phải ngay trên banner',
      (tester) async {
        final repo = liveRepo();
        addTearDown(repo.dispose);
        await tester.pumpWidget(_wrapApp(newContainer(), repo));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('remote-control-toggle-btn')));
        await tester.pumpAndSettle();
        final live = tester.getRect(find.byKey(const Key('screen-live-area')));
        expect(
          find.byKey(const Key('remote-keyboard-toggle-btn')),
          findsOneWidget,
        );
        expect(
          tester
              .getRect(find.byKey(const Key('remote-keyboard-toggle-btn')))
              .bottom,
          lessThanOrEqualTo(live.top + 1),
        );
        expect(
          find.byKey(const Key('remote-right-click-chip')),
          findsOneWidget,
        );
      },
    );
  });

  group('Thanh công cụ toàn màn hình kéo được và thu nhỏ được', () {
    Future<void> openFullscreen(WidgetTester tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container
          .read(serverAddressProvider.notifier)
          .change('192.168.1.99:8787');
      final repo = _FakeScreenRepository(
        initialRemote: true,
        initialStatus: const ScreenStatus(
          streaming: true,
          controlAvailable: true,
          screenLocked: true,
          width: 1280,
          height: 720,
        ),
      );
      addTearDown(repo.dispose);
      await tester.pumpWidget(_wrapApp(container, repo));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('screen-zoom-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('fullscreen-bar-expanded')), findsOneWidget);
    }

    testWidgets('kéo tay cầm đổi vị trí và không ra khỏi khung xem', (
      tester,
    ) async {
      await openFullscreen(tester);
      final bar = find.byKey(const Key('fullscreen-bar-expanded'));
      final start = tester.getTopLeft(bar);

      await tester.drag(
        find.byKey(const Key('fullscreen-bar-drag')),
        const Offset(-150, 120),
      );
      await tester.pumpAndSettle();
      final moved = tester.getTopLeft(bar);
      expect(moved.dx, closeTo(start.dx - 150, 30));
      expect(moved.dy, closeTo(start.dy + 120, 30));

      // Kéo quá xa: bị giới hạn trong khung 800x600
      await tester.drag(
        find.byKey(const Key('fullscreen-bar-drag')),
        const Offset(-5000, 5000),
      );
      await tester.pumpAndSettle();
      final rect = tester.getRect(bar);
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.bottom, lessThanOrEqualTo(600));
    });

    testWidgets(
      'thu nhỏ thành một nút, kéo được, bấm để mở lại; vị trí được giữ',
      (tester) async {
        await openFullscreen(tester);
        final bar = find.byKey(const Key('fullscreen-bar-expanded'));
        final rightEdge = tester.getRect(bar).right;

        await tester.tap(find.byKey(const Key('fullscreen-collapse-bar')));
        await tester.pumpAndSettle();
        expect(bar, findsNothing);
        final handle = find.byKey(const Key('fullscreen-bar-handle'));
        expect(handle, findsOneWidget);
        // Nút thu nhỏ giữ mép phải của thanh
        expect(tester.getRect(handle).right, closeTo(rightEdge, 12));

        final before = tester.getCenter(handle);
        await tester.drag(handle, const Offset(-120, 90));
        await tester.pumpAndSettle();
        final after = tester.getCenter(
          find.byKey(const Key('fullscreen-bar-handle')),
        );
        expect(after.dx, closeTo(before.dx - 120, 30));
        expect(after.dy, closeTo(before.dy + 90, 30));
        final handleRight = tester
            .getRect(find.byKey(const Key('fullscreen-bar-handle')))
            .right;
        // Kéo không được tính là bấm: vẫn đang thu nhỏ
        expect(find.byKey(const Key('fullscreen-bar-expanded')), findsNothing);

        await tester.tap(find.byKey(const Key('fullscreen-bar-handle')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('fullscreen-bar-expanded')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('fullscreen-bar-handle')), findsNothing);
        expect(
          tester
              .getRect(find.byKey(const Key('fullscreen-bar-expanded')))
              .right,
          closeTo(handleRight, 2),
        );
      },
    );

    testWidgets('nút Thu nhỏ thoát toàn màn hình về banner', (tester) async {
      await openFullscreen(tester);
      expect(find.byKey(const Key('fullscreen-unlock')), findsOneWidget);
      await tester.tap(find.byKey(const Key('fullscreen-exit')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('fullscreen-bar-expanded')), findsNothing);
      expect(find.byKey(const Key('screen-live-area')), findsOneWidget);
    });
  });

  group('Không chiếm con trỏ máy chủ khi không cần', () {
    Future<(_FakeScreenRepository, Finder)> openControlled(
      WidgetTester tester,
    ) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container
          .read(serverAddressProvider.notifier)
          .change('192.168.1.99:8787');
      final repo = _FakeScreenRepository(
        initialStatus: const ScreenStatus(
          streaming: true,
          width: 1280,
          height: 720,
          controlAvailable: true,
        ),
        localIps: const ['127.0.0.1', '192.168.1.50'],
        initialRemote: true,
      );
      addTearDown(repo.dispose);
      await tester.pumpWidget(_wrapApp(container, repo));
      await tester.pump();
      repo.pushFrame(_validTinyPng);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
      await tester.pump();
      await _tapScrollable(
        tester,
        find.byKey(const Key('remote-control-toggle-btn')),
      );
      await tester.pumpAndSettle();
      final surface = find.byKey(const Key('remote-control-pointer-surface'));
      await tester.ensureVisible(surface);
      await tester.pump();
      return (repo, surface);
    }

    testWidgets(
      'chỉ rê chuột thì không gửi vị trí (con trỏ máy chủ đứng yên)',
      (tester) async {
        final (repo, surface) = await openControlled(tester);
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: tester.getCenter(surface));
        await mouse.moveTo(tester.getCenter(surface) + const Offset(20, 10));
        await mouse.moveTo(tester.getCenter(surface) + const Offset(40, 20));
        await tester.pump();
        expect(repo.sentInputs.where((e) => e['type'] == 'move'), isEmpty);
      },
    );

    testWidgets('bật "Rê chuột" thì mới gửi vị trí khi rê', (tester) async {
      final (repo, surface) = await openControlled(tester);
      final toggle = find.byKey(const Key('remote-hover-toggle'));
      expect(toggle, findsOneWidget);
      await _tapScrollable(tester, toggle);
      await tester.pumpAndSettle();
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: tester.getCenter(surface));
      await mouse.moveTo(tester.getCenter(surface) + const Offset(30, 15));
      await tester.pump(const Duration(milliseconds: 100));
      expect(repo.sentInputs.where((e) => e['type'] == 'move'), isNotEmpty);
    });

    testWidgets('cuộn đặt vị trí một lần rồi mới cuộn, không gửi move thừa', (
      tester,
    ) async {
      final (repo, surface) = await openControlled(tester);
      final at = tester.getCenter(surface) + const Offset(40, 20);
      final pointer = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(pointer.hover(at));
      await tester.sendEventToBinding(pointer.scroll(const Offset(0, 40)));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.sendEventToBinding(pointer.scroll(const Offset(0, 40)));
      await tester.pump(const Duration(milliseconds: 100));
      final types = repo.sentInputs.map((e) => e['type']).toList();
      expect(types.where((t) => t == 'scroll').length, 2);
      expect(types.where((t) => t == 'move').length, 1);
      expect(types.indexOf('move'), lessThan(types.indexOf('scroll')));
    });

    testWidgets('bấm vẫn gửi nút chuột như cũ khi Rê chuột tắt', (
      tester,
    ) async {
      final (repo, surface) = await openControlled(tester);
      final g = await tester.startGesture(
        tester.getCenter(surface),
        kind: PointerDeviceKind.mouse,
        buttons: kPrimaryMouseButton,
      );
      await tester.pump();
      await g.up();
      await tester.pump();
      expect(repo.sentInputs.where((e) => e['type'] == 'mouse_down').length, 1);
      expect(repo.sentInputs.where((e) => e['type'] == 'mouse_up').length, 1);
    });

    testWidgets('banner vẫn một hàng khi có nút Rê chuột', (tester) async {
      await openControlled(tester);
      final banner = find.byKey(const Key('screen-display-selector'));
      expect(banner, findsOneWidget);
      expect(tester.getSize(banner).height, lessThan(56));
      expect(find.byKey(const Key('remote-hover-toggle')), findsOneWidget);
    });
  });

  group('Window selection UI', () {
    const calc = ScreenWindowInfo(
      id: 77,
      title: 'Calculator',
      app: 'org.gnome.Calculator',
      width: 360,
      height: 616,
    );

    ProviderContainer newContainer() {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(serverAddressProvider.notifier).change('localhost:8787');
      return container;
    }

    testWidgets('ScreenStatus đọc source và activeWindow từ server', (
      tester,
    ) async {
      final st = ScreenStatus.fromJson({
        'streaming': true,
        'source': 'window',
        'activeWindow': {'id': 5, 'title': 'Hộp thư', 'app': 'Mail'},
        'width': 360,
        'height': 616,
      });
      expect(st.isWindowSource, isTrue);
      expect(st.activeWindow?.label, 'Hộp thư');
      expect(ScreenStatus.fromJson({'streaming': true}).source, 'monitor');
      final list = ScreenWindowList.fromJson({
        'ok': false,
        'error': 'Chưa bật tiện ích',
        'needsExtension': true,
      });
      expect(list.needsExtension, isTrue);
      expect(list.windows, isEmpty);
    });

    testWidgets('chọn app khi chưa chia sẻ màn hình', (tester) async {
      final container = newContainer();
      final switching = Completer<ScreenStatus>();
      int? picked;
      final repo = _FakeScreenRepository(
        initialStatus: const ScreenStatus(),
        onFetchWindows: () async =>
            const ScreenWindowList(ok: true, windows: [calc]),
        onSelectWindow: (id) {
          picked = id;
          return switching.future;
        },
      );
      addTearDown(repo.dispose);

      await tester.pumpWidget(_wrapApp(container, repo));
      await tester.pumpAndSettle();
      final picker = find.byKey(const Key('screen-window-picker'));
      expect(picker, findsOneWidget);
      expect(find.byKey(const Key('screen-live-area')), findsNothing);

      await tester.tap(picker);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('screen-window-77')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(picked, 77);
      expect(
        find.text('Đang chuyển sang cửa sổ "Calculator"…'),
        findsOneWidget,
      );
      expect(tester.widget<IconButton>(picker).onPressed, isNull);
      expect(find.byKey(const Key('screen-live-area')), findsNothing);

      switching.complete(
        const ScreenStatus(
          streaming: true,
          source: 'window',
          activeWindow: calc,
          width: 360,
          height: 616,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Cửa sổ: Calculator'), findsOneWidget);
      expect(find.byKey(const Key('screen-live-area')), findsOneWidget);
    });

    testWidgets('chọn cửa sổ: hiện bận ngay, chỉ đổi khi máy chủ xác nhận', (
      tester,
    ) async {
      final container = newContainer();
      final switching = Completer<ScreenStatus>();
      int? picked;
      final repo = _FakeScreenRepository(
        initialStatus: const ScreenStatus(
          streaming: true,
          controlAvailable: true,
          screens: [
            ScreenDisplayInfo(
              index: 0,
              name: 'Màn hình #1',
              width: 1920,
              height: 1080,
              active: true,
            ),
          ],
        ),
        onFetchWindows: () async => const ScreenWindowList(
          ok: true,
          windows: [
            calc,
            ScreenWindowInfo(id: 78, title: '', app: 'Terminal'),
          ],
        ),
        onSelectWindow: (id) {
          picked = id;
          return switching.future;
        },
      );
      addTearDown(repo.dispose);

      await tester.pumpWidget(_wrapApp(container, repo));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('screen-window-picker')), findsOneWidget);
      expect(find.byKey(const Key('screen-window-back')), findsNothing);

      await tester.tap(find.byKey(const Key('screen-window-picker')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('screen-window-sheet')), findsOneWidget);
      expect(find.text('Calculator'), findsOneWidget);
      // Cửa sổ không tiêu đề dùng tên app
      expect(find.text('Terminal'), findsNWidgets(2)); // tiêu đề + tên app

      await tester.tap(find.byKey(const Key('screen-window-77')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(picked, 77);
      expect(
        find.text('Đang chuyển sang cửa sổ "Calculator"…'),
        findsOneWidget,
      );
      // Chưa xác nhận: vẫn là quay màn hình
      expect(find.byKey(const Key('screen-reselect-btn')), findsNothing);
      expect(find.byKey(const Key('screen-window-back')), findsNothing);
      expect(
        tester
            .widget<IconButton>(find.byKey(const Key('screen-window-picker')))
            .onPressed,
        isNull,
      );

      switching.complete(
        const ScreenStatus(
          streaming: true,
          controlAvailable: true,
          width: 360,
          height: 616,
          source: 'window',
          activeWindow: calc,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Cửa sổ: Calculator'), findsOneWidget);
      expect(find.byKey(const Key('screen-window-back')), findsOneWidget);
      expect(find.byKey(const Key('screen-reselect-btn')), findsNothing);
      expect(find.text('Đang chuyển sang cửa sổ "Calculator"…'), findsNothing);
    });

    testWidgets('chưa bật tiện ích GNOME: báo rõ lý do, không có danh sách', (
      tester,
    ) async {
      final container = newContainer();
      final repo = _FakeScreenRepository(
        initialStatus: const ScreenStatus(streaming: true),
        onFetchWindows: () async => const ScreenWindowList(
          ok: false,
          needsExtension: true,
          error: 'Chưa cài tiện ích GNOME "muop-windows@muop.vn".',
        ),
      );
      addTearDown(repo.dispose);
      await tester.pumpWidget(_wrapApp(container, repo));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('screen-window-picker')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('screen-window-error')), findsOneWidget);
      expect(find.textContaining('muop-windows@muop.vn'), findsOneWidget);
    });

    testWidgets(
      'không có cửa sổ nào: hiện trạng thái rỗng; lỗi mạng: hiện lỗi và tải lại được',
      (tester) async {
        final container = newContainer();
        var calls = 0;
        final repo = _FakeScreenRepository(
          initialStatus: const ScreenStatus(streaming: true),
          onFetchWindows: () async {
            calls++;
            if (calls == 1) {
              throw StateError(
                'Hết thời gian chờ danh sách cửa sổ từ máy chủ.',
              );
            }
            return const ScreenWindowList(ok: true);
          },
        );
        addTearDown(repo.dispose);
        await tester.pumpWidget(_wrapApp(container, repo));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('screen-window-picker')));
        await tester.pumpAndSettle();
        expect(
          find.text('Hết thời gian chờ danh sách cửa sổ từ máy chủ.'),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const Key('screen-window-refresh')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('screen-window-empty')), findsOneWidget);
        expect(calls, 2);
      },
    );

    testWidgets(
      'chọn cửa sổ lỗi: báo lỗi tiếng Việt, vẫn quay màn hình, không kẹt bận',
      (tester) async {
        final container = newContainer();
        final repo = _FakeScreenRepository(
          initialStatus: const ScreenStatus(streaming: true),
          onFetchWindows: () async =>
              const ScreenWindowList(ok: true, windows: [calc]),
          onSelectWindow: (_) async => throw StateError('Cửa sổ đã đóng'),
        );
        addTearDown(repo.dispose);
        await tester.pumpWidget(_wrapApp(container, repo));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('screen-window-picker')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('screen-window-77')));
        await tester.pumpAndSettle();
        expect(find.text('Cửa sổ đã đóng'), findsOneWidget);
        expect(find.byKey(const Key('screen-reselect-btn')), findsNothing);
        expect(
          tester
              .widget<IconButton>(find.byKey(const Key('screen-window-picker')))
              .onPressed,
          isNotNull,
        );
      },
    );

    testWidgets(
      'cửa sổ đã đóng: hiện thẻ có nút quay lại toàn màn hình, đổi tại chỗ khi server xác nhận',
      (tester) async {
        final container = newContainer();
        final back = Completer<ScreenStatus>();
        int? selected;
        final repo = _FakeScreenRepository(
          initialStatus: const ScreenStatus(
            streaming: false,
            source: 'window',
            activeWindow: calc,
            error: 'Cửa sổ đã đóng',
          ),
          onSelectScreen: (i) {
            selected = i;
            return back.future;
          },
        );
        addTearDown(repo.dispose);
        await tester.pumpWidget(_wrapApp(container, repo));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('screen-window-ended')), findsOneWidget);
        expect(find.textContaining('Cửa sổ đã đóng: Calculator'), findsWidgets);

        await tester.tap(find.byKey(const Key('screen-window-ended-back')));
        await tester.pump();
        expect(selected, 0);
        expect(find.text('Đang quay lại toàn màn hình…'), findsOneWidget);
        expect(find.byKey(const Key('screen-window-ended-back')), findsNothing);

        back.complete(
          const ScreenStatus(streaming: true, controlAvailable: true),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('screen-window-ended')), findsNothing);
        expect(find.byKey(const Key('screen-reselect-btn')), findsNothing);
      },
    );
  });

  group('Multi-screen selection UI', () {
    testWidgets(
      'hiện các nút chọn màn hình, phản hồi bận ngay khi bấm và đổi theo xác nhận server',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container.read(serverAddressProvider.notifier).change('localhost:8787');

        const screens = [
          ScreenDisplayInfo(
            index: 0,
            name: 'Màn hình #1',
            width: 2560,
            height: 1440,
            active: true,
          ),
          ScreenDisplayInfo(
            index: 1,
            name: 'Màn hình #2',
            width: 1920,
            height: 1080,
            active: false,
          ),
        ];
        final switchCompleter = Completer<ScreenStatus>();
        int? selectedIndex;

        final repo = _FakeScreenRepository(
          initialStatus: const ScreenStatus(
            streaming: true,
            width: 2560,
            height: 1440,
            controlAvailable: true,
            activeScreen: 0,
            screens: screens,
          ),
          onSelectScreen: (idx) {
            selectedIndex = idx;
            return switchCompleter.future;
          },
        );
        addTearDown(repo.dispose);

        await tester.pumpWidget(_wrapApp(container, repo));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('screen-display-selector')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('screen-select-0')), findsOneWidget);
        expect(find.byKey(const Key('screen-select-1')), findsOneWidget);
        expect(find.byKey(const Key('screen-reselect-btn')), findsNothing);
        expect(find.byTooltip('Chọn lại màn hình'), findsNothing);

        await tester.tap(find.byKey(const Key('screen-select-1')));
        await tester.pump();

        expect(selectedIndex, 1);
        expect(find.text('Đang chuyển sang màn hình #2…'), findsOneWidget);
        final chip0 = tester.widget<ChoiceChip>(
          find.byKey(const Key('screen-select-0')),
        );
        expect(chip0.onSelected, isNull);

        switchCompleter.complete(
          const ScreenStatus(
            streaming: true,
            width: 1920,
            height: 1080,
            controlAvailable: true,
            activeScreen: 1,
            screens: [
              ScreenDisplayInfo(
                index: 0,
                name: 'Màn hình #1',
                width: 2560,
                height: 1440,
                active: false,
              ),
              ScreenDisplayInfo(
                index: 1,
                name: 'Màn hình #2',
                width: 1920,
                height: 1080,
                active: true,
              ),
            ],
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Đang chuyển sang màn hình #2…'), findsNothing);
        final chip1After = tester.widget<ChoiceChip>(
          find.byKey(const Key('screen-select-1')),
        );
        expect(chip1After.selected, isTrue);
        expect(chip1After.onSelected, isNotNull);
      },
    );

    testWidgets(
      'lỗi khi chuyển màn hình tắt trạng thái bận và hiện lỗi tiếng Việt',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container.read(serverAddressProvider.notifier).change('localhost:8787');

        const screens = [
          ScreenDisplayInfo(
            index: 0,
            name: 'Màn hình #1',
            width: 2560,
            height: 1440,
            active: true,
          ),
          ScreenDisplayInfo(
            index: 1,
            name: 'Màn hình #2',
            width: 1920,
            height: 1080,
            active: false,
          ),
        ];

        final repo = _FakeScreenRepository(
          initialStatus: const ScreenStatus(
            streaming: true,
            activeScreen: 0,
            screens: screens,
          ),
          onSelectScreen: (_) async => throw StateError('screen select failed'),
        );
        addTearDown(repo.dispose);

        await tester.pumpWidget(_wrapApp(container, repo));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('screen-select-1')));
        await tester.pumpAndSettle();

        expect(find.text('Đang chuyển sang màn hình #2…'), findsNothing);
        expect(find.textContaining('screen select failed'), findsOneWidget);
        final chip0 = tester.widget<ChoiceChip>(
          find.byKey(const Key('screen-select-0')),
        );
        expect(chip0.onSelected, isNotNull);
      },
    );

    testWidgets(
      'chọn lại màn hình chỉ ở tray máy chủ: banner không có nút chọn lại màn hình',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container.read(serverAddressProvider.notifier).change('localhost:8787');

        final repo = _FakeScreenRepository(
          initialStatus: const ScreenStatus(
            streaming: true,
            activeScreen: 0,
            screens: [
              ScreenDisplayInfo(
                index: 0,
                name: 'Màn hình #1',
                width: 1920,
                height: 1080,
                active: true,
              ),
            ],
          ),
        );
        addTearDown(repo.dispose);

        await tester.pumpWidget(_wrapApp(container, repo));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('screen-display-selector')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('screen-reselect-btn')), findsNothing);
        expect(find.byTooltip('Chọn nhiều màn hình'), findsNothing);
        expect(find.byTooltip('Chọn lại màn hình'), findsNothing);
      },
    );

    testWidgets(
      'trạng thái chờ xác nhận (starting=true) có nút Hủy chờ phản hồi ngay và gỡ kẹt',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container.read(serverAddressProvider.notifier).change('localhost:8787');

        final stopCompleter = Completer<ScreenStatus>();
        var stopCalls = 0;

        final repo = _FakeScreenRepository(
          initialStatus: const ScreenStatus(streaming: false, starting: true),
          onStopScreen: () {
            stopCalls++;
            return stopCompleter.future;
          },
        );
        addTearDown(repo.dispose);

        await tester.pumpWidget(_wrapApp(container, repo));
        await tester.pump();

        expect(
          find.byKey(const Key('screen-starting-actions')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('screen-cancel-start-btn')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('screen-reopen-select-btn')), findsNothing);

        await tester.tap(find.byKey(const Key('screen-cancel-start-btn')));
        await tester.pump();

        expect(stopCalls, 1);
        expect(find.text('Đang hủy chờ…'), findsOneWidget);

        stopCompleter.complete(
          const ScreenStatus(streaming: false, starting: false),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('screen-starting-actions')), findsNothing);
        expect(find.byKey(const Key('screen-start-btn')), findsNothing);
        expect(find.byKey(const Key('screen-start-hint')), findsOneWidget);
      },
    );

    testWidgets(
      'đổi màn hình xoá khung cũ nếu màn mới chưa kịp gửi khung, rồi vẽ khung mới khi có',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container.read(serverAddressProvider.notifier).change('localhost:8787');

        const screens = [
          ScreenDisplayInfo(
            index: 0,
            name: '1 (2560×1080)',
            width: 2560,
            height: 1080,
            active: true,
          ),
          ScreenDisplayInfo(
            index: 1,
            name: '0 (1920×1080)',
            width: 1920,
            height: 1080,
            active: false,
          ),
        ];

        final repo = _FakeScreenRepository(
          initialStatus: const ScreenStatus(
            streaming: true,
            width: 2560,
            height: 1080,
            activeScreen: 0,
            screens: screens,
          ),
          onSelectScreen: (idx) async => ScreenStatus(
            streaming: true,
            width: idx == 1 ? 1920 : 2560,
            height: 1080,
            activeScreen: idx,
            screens: [
              ScreenDisplayInfo(
                index: 0,
                name: '1 (2560×1080)',
                width: 2560,
                height: 1080,
                active: idx == 0,
              ),
              ScreenDisplayInfo(
                index: 1,
                name: '0 (1920×1080)',
                width: 1920,
                height: 1080,
                active: idx == 1,
              ),
            ],
          ),
        );
        addTearDown(repo.dispose);

        await tester.pumpWidget(_wrapApp(container, repo));
        await tester.pump();
        repo.pushFrame(_validTinyPng);
        for (var i = 0; i < 3; i++) {
          await tester.pump();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
        }
        await tester.pump();

        final painterBefore =
            tester
                    .widget<CustomPaint>(
                      find.byKey(const Key('remote-tile-custom-paint')),
                    )
                    .painter!
                as TileCanvasPainter;
        expect(painterBefore.controller.hasImage, isTrue);

        await tester.tap(find.byKey(const Key('screen-select-1')));
        await tester.pumpAndSettle();

        // Chưa có khung mới từ màn 0 -> đã xoá khung cũ của màn 1
        expect(painterBefore.controller.hasImage, isFalse);

        // Khi màn 0 đẩy khung mới -> hiển thị bình thường
        repo.pushFrame(_validTinyPng);
        for (var i = 0; i < 3; i++) {
          await tester.pump();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
        }
        await tester.pump();
        expect(painterBefore.controller.hasImage, isTrue);
      },
    );

    testWidgets(
      'server trả lỗi chọn màn: thẻ lỗi hiện chữ tiếng Việt và các nút mở khóa lại',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container.read(serverAddressProvider.notifier).change('localhost:8787');

        const screens = [
          ScreenDisplayInfo(
            index: 0,
            name: 'Màn hình #1',
            width: 2560,
            height: 1440,
            active: true,
          ),
          ScreenDisplayInfo(
            index: 2,
            name: 'Màn hình #3',
            width: 1920,
            height: 1080,
            active: false,
          ),
        ];
        final pending = Completer<ScreenStatus>();
        final repo = _FakeScreenRepository(
          initialStatus: const ScreenStatus(
            streaming: true,
            activeScreen: 0,
            screens: screens,
          ),
          onSelectScreen: (_) => pending.future,
        );
        addTearDown(repo.dispose);

        await tester.pumpWidget(_wrapApp(container, repo));
        await tester.pumpAndSettle();

        // Chip chỉ hiện cho các màn có trong status.screens (0 và 2, không có 1)
        expect(find.byKey(const Key('screen-select-0')), findsOneWidget);
        expect(find.byKey(const Key('screen-select-1')), findsNothing);
        expect(find.byKey(const Key('screen-select-2')), findsOneWidget);

        await tester.tap(find.byKey(const Key('screen-select-2')));
        await tester.pump();

        expect(find.text('Đang chuyển sang màn hình #3…'), findsOneWidget);
        expect(
          tester
              .widget<ChoiceChip>(find.byKey(const Key('screen-select-0')))
              .onSelected,
          isNull,
        );
        expect(
          tester
              .widget<ChoiceChip>(find.byKey(const Key('screen-select-2')))
              .onSelected,
          isNull,
        );

        pending.completeError(
          StateError(
            'Màn hình #3 không còn trong phiên chia sẻ hiện tại. Hãy chọn lại ở menu máy chủ.',
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Đang chuyển sang màn hình #3…'), findsNothing);
        final errorCard = find.byKey(const Key('screen-select-error'));
        expect(errorCard, findsOneWidget);
        expect(
          find.descendant(
            of: errorCard,
            matching: find.text(
              'Màn hình #3 không còn trong phiên chia sẻ hiện tại. Hãy chọn lại ở menu máy chủ.',
            ),
          ),
          findsOneWidget,
        );
        final chip0 = tester.widget<ChoiceChip>(
          find.byKey(const Key('screen-select-0')),
        );
        final chip2 = tester.widget<ChoiceChip>(
          find.byKey(const Key('screen-select-2')),
        );
        expect(chip0.selected, isTrue);
        expect(chip0.onSelected, isNotNull);
        expect(chip2.selected, isFalse);
        expect(chip2.onSelected, isNotNull);
      },
    );

    testWidgets(
      'nút screen-window-back hiện Đang quay lại toàn màn hình ngay khi bấm và chỉ đổi khi server xác nhận',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container.read(serverAddressProvider.notifier).change('localhost:8787');

        const calc = ScreenWindowInfo(
          id: 77,
          title: 'Calculator',
          app: 'org.gnome.Calculator',
          width: 360,
          height: 616,
        );
        const screens = [
          ScreenDisplayInfo(
            index: 0,
            name: 'Màn hình #1',
            width: 1920,
            height: 1080,
            active: true,
          ),
          ScreenDisplayInfo(
            index: 1,
            name: 'Màn hình #2',
            width: 2560,
            height: 1440,
            active: false,
          ),
        ];
        final backCompleter = Completer<ScreenStatus>();
        int? selectedIndex;
        final repo = _FakeScreenRepository(
          initialStatus: const ScreenStatus(
            streaming: true,
            source: 'window',
            activeWindow: calc,
            activeScreen: 0,
            screens: screens,
            width: 360,
            height: 616,
          ),
          onSelectScreen: (index) {
            selectedIndex = index;
            return backCompleter.future;
          },
        );
        addTearDown(repo.dispose);

        await tester.pumpWidget(_wrapApp(container, repo));
        await tester.pumpAndSettle();

        final backBtn = find.byKey(const Key('screen-window-back'));
        expect(backBtn, findsOneWidget);
        expect(find.text('Cửa sổ: Calculator'), findsOneWidget);

        // Quy tắc 00.1 & 00.2: phản hồi bận ngay, khóa nút, chưa đổi nguồn trước khi server xác nhận
        await tester.tap(backBtn);
        await tester.pump();

        expect(selectedIndex, 0);
        expect(find.text('Đang quay lại toàn màn hình…'), findsOneWidget);
        expect(tester.widget<IconButton>(backBtn).onPressed, isNull);
        expect(find.text('Cửa sổ: Calculator'), findsOneWidget);
        expect(find.byKey(const Key('screen-select-0')), findsNothing);

        // Server xác nhận quay lại toàn màn hình -> đổi trạng thái tại chỗ
        backCompleter.complete(
          const ScreenStatus(
            streaming: true,
            source: 'monitor',
            activeScreen: 0,
            screens: screens,
            width: 1920,
            height: 1080,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Đang quay lại toàn màn hình…'), findsNothing);
        expect(find.byKey(const Key('screen-window-back')), findsNothing);
        expect(find.text('Màn hình (2)'), findsOneWidget);
        expect(find.byKey(const Key('screen-select-0')), findsOneWidget);
        expect(find.byKey(const Key('screen-select-1')), findsOneWidget);
      },
    );

    testWidgets('bấm chip màn đang chọn không gọi repo', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(serverAddressProvider.notifier).change('localhost:8787');

      var selectCalls = 0;
      const screens = [
        ScreenDisplayInfo(
          index: 0,
          name: 'Màn hình #1',
          width: 2560,
          height: 1440,
          active: true,
        ),
        ScreenDisplayInfo(
          index: 1,
          name: 'Màn hình #2',
          width: 1920,
          height: 1080,
          active: false,
        ),
      ];
      final repo = _FakeScreenRepository(
        initialStatus: const ScreenStatus(
          streaming: true,
          activeScreen: 0,
          screens: screens,
        ),
        onSelectScreen: (index) async {
          selectCalls++;
          return ScreenStatus(
            streaming: true,
            activeScreen: index,
            screens: screens,
          );
        },
      );
      addTearDown(repo.dispose);

      await tester.pumpWidget(_wrapApp(container, repo));
      await tester.pumpAndSettle();

      final chip0 = find.byKey(const Key('screen-select-0'));
      expect(tester.widget<ChoiceChip>(chip0).selected, isTrue);

      await tester.tap(chip0);
      await tester.pumpAndSettle();

      expect(selectCalls, 0);
      expect(find.text('Đang chuyển sang màn hình #1…'), findsNothing);
      expect(find.byKey(const Key('screen-select-error')), findsNothing);
    });
  });
}
