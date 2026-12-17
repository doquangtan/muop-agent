import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/state/server_address_provider.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/bridge/domain/bridge_entities.dart';
import 'package:muop_agent/features/bridge/domain/bridge_repository.dart';
import 'package:muop_agent/features/screen/domain/remote_host_check.dart';
import 'package:muop_agent/features/screen/domain/remote_key_map.dart';
import 'package:muop_agent/features/screen/domain/screen_entities.dart';
import 'package:muop_agent/features/screen/domain/screen_repository.dart';
import 'package:muop_agent/features/screen/presentation/screen_stream_screen.dart';
import 'package:muop_agent/features/screen/presentation/tile_canvas_controller.dart';

/// Ảnh PNG 1x1 hợp lệ cho Image.memory trong widget test (kích thước tối giản)
final Uint8List _validTinyPng = Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
  0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41,
  0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
  0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
  0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
  0x44, 0xAE, 0x42, 0x60, 0x82,
]);

class _FakeScreenRepository implements ScreenRepository {
  _FakeScreenRepository({
    ScreenStatus initialStatus = const ScreenStatus(),
    this.localIps = const ['127.0.0.1', '192.168.1.50'],
    bool? initialRemote,
    this.onEnableControl,
    this.onFetchStatus,
    this.onSelectScreen,
    this.onReselectScreens,
    this.onStopScreen,
  })  : _current = initialStatus,
        _isRemote = initialRemote;

  ScreenStatus _current;
  final bool? _isRemote;
  final List<String> localIps;
  final Future<ScreenStatus> Function()? onEnableControl;
  final Future<ScreenStatus> Function(int index)? onSelectScreen;
  final Future<ScreenStatus> Function()? onReselectScreens;
  final Future<ScreenStatus> Function()? onStopScreen;

  final List<Map<String, dynamic>> sentInputs = [];
  int refreshCalls = 0;
  int disposeCalls = 0;
  final Future<ScreenStatus> Function()? onFetchStatus;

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
        tiles: [
          ScreenTile(x: x, y: y, width: 128, height: 128, jpeg: bytes),
        ],
      ),
    );
  }

  @override
  void dispose() {
    disposeCalls++;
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
  Future<ScreenStatus> reselectScreens() async {
    final handler = onReselectScreens;
    if (handler != null) {
      final next = await handler();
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
    if (onFetchStatus != null) return onFetchStatus!();
    return _current;
  }

  @override
  String viewerUrl(String serverViewerUrl) => serverViewerUrl;
}

class _FakeBridgeRepository implements BridgeRepository {
  _FakeBridgeRepository({
    this.status = const BridgeStatus(url: '', connected: false, error: ''),
    this.hostname = '',
  });

  final BridgeStatus status;
  final String hostname;
  final StreamController<BridgeEvent> _events =
      StreamController<BridgeEvent>.broadcast();

  void dispose() => _events.close();

  @override
  Future<BridgeStatus> fetchStatus(String address) async => status;

  @override
  Future<PeerMeta> fetchPeerMeta(String address) async => PeerMeta(
        ok: hostname.isNotEmpty,
        hostname: hostname,
        models: const [],
        labels: const {},
        error: '',
      );

  @override
  Stream<BridgeEvent> watchEvents() => _events.stream;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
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

Widget _wrapApp(
  ProviderContainer container,
  _FakeScreenRepository repo, {
  BridgeRepository? bridgeRepo,
  ScreenRepository Function(String peerUrl)? peerFactory,
}) {
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      theme: buildAppTheme(
        brightness: Brightness.dark,
        seedColor: const Color(0xFF4C8DFF),
      ),
      home: ScreenStreamScreen(
        repository: repo,
        bridgeRepository: bridgeRepo ?? _FakeBridgeRepository(),
        peerRepositoryFactory: peerFactory,
      ),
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

    test('tôn trọng xác nhận từ server (chặn cả trên Web mở cùng máy qua IP LAN)', () {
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
    });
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
        0xFF, 0xD8,
        0xFF, 0xE0, 0x00, 0x04, 0x4A, 0x46,
        0xFF, 0xC0, 0x00, 0x0B, 0x08, 0x02, 0xD0, 0x05, 0x00, 0x01, 0x01, 0x11, 0x00,
        0xFF, 0xD9,
      ]);
      expect(parseJpegDimensions(jpeg), (width: 1280, height: 720));
    });
  });

  group('ScreenStreamScreen remote control widget tests', () {
    testWidgets('kết nối máy hiện tại (localhost hoặc trùng IP LAN): khoá hoàn toàn remote control',
        (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(serverAddressProvider.notifier).change('192.168.1.50:8787');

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
      expect(find.byKey(const Key('remote-control-toggle-btn')), findsNothing);
      expect(find.byKey(const Key('remote-control-pointer-surface')), findsNothing);
      expect(repo.sentInputs, isEmpty);
    });

    testWidgets('kết nối thiết bị khác: bật điều khiển, gửi chuột/bàn phím và nhả phím khi tắt',
        (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(serverAddressProvider.notifier).change('192.168.1.99:8787');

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
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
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
      await tester.ensureVisible(find.byKey(const Key('remote-tile-custom-paint')));
      await tester.pump();

      // Hồi quy lỗi đen màn hình: bật Remote Control xong vẫn giữ nguyên ảnh nền và nhận delta tile
      final paintFinder = find.byKey(const Key('remote-tile-custom-paint'));
      expect(paintFinder, findsOneWidget);
      final painter =
          tester.widget<CustomPaint>(paintFinder).painter! as TileCanvasPainter;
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
      expect(
        repo.sentInputs.where((e) => e['type'] == 'mouse_up').length,
        1,
      );
      final downEvent =
          repo.sentInputs.firstWhere((e) => e['type'] == 'mouse_down');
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
      expect(
        repo.sentInputs.any((e) => e['type'] == 'release_all'),
        isTrue,
      );
    });

    testWidgets('chưa có quyền điều khiển: bấm xin quyền hiện bận ngay, rồi chuyển trạng thái khi server xác nhận',
        (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(serverAddressProvider.notifier).change('192.168.1.99:8787');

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

      expect(find.byKey(const Key('remote-control-toggle-btn')), findsOneWidget);
      expect(find.byKey(const Key('remote-enable-control-btn')), findsNothing);
    });

    testWidgets('xin quyền bị lỗi: tắt trạng thái bận và hiển thị thông báo tiếng Việt rõ ràng',
        (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(serverAddressProvider.notifier).change('192.168.1.99:8787');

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

      expect(find.text('Người dùng đã hủy hộp thoại cấp quyền.'), findsOneWidget);
      expect(find.text('Bật quyền điều khiển từ xa'), findsOneWidget);
    });

    testWidgets('đổi địa chỉ server từ máy khác về localhost: tự tắt điều khiển và nhả phím',
        (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(serverAddressProvider.notifier).change('192.168.1.99:8787');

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
      expect(find.text('Đang điều khiển (Bấm để tắt)'), findsOneWidget);

      // Chuyển sang máy hiện tại -> tự nhả phím và ẩn nút điều khiển
      container.read(serverAddressProvider.notifier).change('localhost:8787');
      await tester.pumpAndSettle();

      expect(repo.sentInputs.any((e) => e['type'] == 'release_all'), isTrue);
      expect(find.textContaining('Đang kết nối máy hiện tại'), findsOneWidget);
      expect(find.byKey(const Key('remote-control-toggle-btn')), findsNothing);
    });

    testWidgets('chuyển sang màn hình máy cầu nối (Bridge) ngay trên máy cục bộ để điều khiển từ xa',
        (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(serverAddressProvider.notifier).change('localhost:8787');

      final mainRepo = _FakeScreenRepository(
        initialStatus: const ScreenStatus(
          streaming: true,
          width: 1920,
          height: 1080,
          controlAvailable: true,
        ),
        localIps: const ['127.0.0.1', '192.168.31.96'],
        initialRemote: false,
      );
      addTearDown(mainRepo.dispose);

      final peerRepo = _FakeScreenRepository(
        initialStatus: const ScreenStatus(
          streaming: true,
          width: 1920,
          height: 1080,
          controlAvailable: true,
        ),
        localIps: const ['127.0.0.1', '192.168.31.96'],
        initialRemote: true,
      );
      addTearDown(peerRepo.dispose);

      final bridgeRepo = _FakeBridgeRepository(
        status: const BridgeStatus(
          url: 'http://192.168.31.149:8787',
          connected: true,
          error: '',
        ),
        hostname: 'Johns-Mac-Mini',
      );
      addTearDown(bridgeRepo.dispose);

      String? connectedPeerUrl;
      await tester.pumpWidget(
        _wrapApp(
          container,
          mainRepo,
          bridgeRepo: bridgeRepo,
          peerFactory: (url) {
            connectedPeerUrl = url;
            return peerRepo;
          },
        ),
      );
      await tester.pumpAndSettle();

      // Đang ở máy chính (localhost): hiện thanh chuyển sang máy bridge và khoá remote control máy cục bộ
      expect(find.byKey(const Key('screen-machine-switcher')), findsOneWidget);
      expect(find.text('Johns-Mac-Mini'), findsOneWidget);
      expect(find.byKey(const Key('remote-control-toggle-btn')), findsNothing);

      // Chuyển sang máy cầu nối -> kết nối trực tiếp peerRepo và mở khoá điều khiển chuột/bàn phím
      await tester.tap(find.byKey(const Key('screen-switch-bridge')));
      await tester.pumpAndSettle();
      expect(connectedPeerUrl, 'http://192.168.31.149:8787');

      peerRepo.pushFrame(_validTinyPng);
      for (var i = 0; i < 3; i++) {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
      }
      await tester.pump();

      final toggleBtn = find.byKey(const Key('remote-control-toggle-btn'));
      await _tapScrollable(tester, toggleBtn);
      await tester.pumpAndSettle();

      final surface = find.byKey(const Key('remote-control-pointer-surface'));
      await tester.scrollUntilVisible(
        surface,
        -120,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      final gesture = await tester.startGesture(
        tester.getCenter(surface),
        kind: PointerDeviceKind.mouse,
        buttons: kPrimaryMouseButton,
      );
      await tester.pump();
      await gesture.up();
      await tester.pump();

      // Input đi sang máy cầu nối (peerRepo), KHÔNG chạm vào máy chính (mainRepo)
      expect(peerRepo.sentInputs.any((e) => e['type'] == 'mouse_down'), isTrue);
      expect(mainRepo.sentInputs, isEmpty);

      // Quay lại máy chính -> tự gửi release_all và đóng kết nối máy cầu nối
      await tester.ensureVisible(find.byKey(const Key('screen-switch-main')));
      await tester.tap(find.byKey(const Key('screen-switch-main')));
      await tester.pumpAndSettle();
      expect(peerRepo.sentInputs.any((e) => e['type'] == 'release_all'), isTrue);
      expect(peerRepo.disposeCalls, greaterThanOrEqualTo(1));
      expect(find.byKey(const Key('remote-control-toggle-btn')), findsNothing);
    });

    testWidgets('máy cầu nối mất kết nối: hiện lỗi rõ ràng và nút Thử lại, không kẹt trạng thái bận',
        (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(serverAddressProvider.notifier).change('localhost:8787');

      final mainRepo = _FakeScreenRepository(
        initialStatus: const ScreenStatus(streaming: true),
        localIps: const ['127.0.0.1'],
      );
      addTearDown(mainRepo.dispose);

      final offlinePeer = _FakeScreenRepository(
        onFetchStatus: () async => throw StateError('Connection refused'),
      );
      addTearDown(offlinePeer.dispose);

      final bridgeRepo = _FakeBridgeRepository(
        status: const BridgeStatus(
          url: 'http://192.168.31.149:8787',
          connected: false,
          error: 'Connection refused',
        ),
        hostname: 'Mac-Mini',
      );
      addTearDown(bridgeRepo.dispose);

      await tester.pumpWidget(
        _wrapApp(
          container,
          mainRepo,
          bridgeRepo: bridgeRepo,
          peerFactory: (_) => offlinePeer,
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('screen-switch-bridge')));
      await tester.pumpAndSettle();

      expect(find.textContaining('Không kết nối được máy cầu nối'), findsOneWidget);
      expect(find.byKey(const Key('screen-retry-target-btn')), findsOneWidget);
    });
  });

  group('Multi-screen selection UI', () {
    testWidgets('hiện các nút chọn màn hình, phản hồi bận ngay khi bấm và đổi theo xác nhận server',
        (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(serverAddressProvider.notifier).change('localhost:8787');

      const screens = [
        ScreenDisplayInfo(index: 0, name: 'Màn hình #1', width: 2560, height: 1440, active: true),
        ScreenDisplayInfo(index: 1, name: 'Màn hình #2', width: 1920, height: 1080, active: false),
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

      expect(find.byKey(const Key('screen-display-selector')), findsOneWidget);
      expect(find.byKey(const Key('screen-select-0')), findsOneWidget);
      expect(find.byKey(const Key('screen-select-1')), findsOneWidget);
      expect(find.byKey(const Key('screen-reselect-btn')), findsOneWidget);
      expect(find.text('Chọn lại'), findsOneWidget);

      await tester.tap(find.byKey(const Key('screen-select-1')));
      await tester.pump();

      expect(selectedIndex, 1);
      expect(find.text('Đang chuyển sang màn hình #2…'), findsOneWidget);
      final chip0 = tester.widget<ChoiceChip>(find.byKey(const Key('screen-select-0')));
      expect(chip0.onSelected, isNull);

      switchCompleter.complete(
        const ScreenStatus(
          streaming: true,
          width: 1920,
          height: 1080,
          controlAvailable: true,
          activeScreen: 1,
          screens: [
            ScreenDisplayInfo(index: 0, name: 'Màn hình #1', width: 2560, height: 1440, active: false),
            ScreenDisplayInfo(index: 1, name: 'Màn hình #2', width: 1920, height: 1080, active: true),
          ],
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Đang chuyển sang màn hình #2…'), findsNothing);
      final chip1After = tester.widget<ChoiceChip>(find.byKey(const Key('screen-select-1')));
      expect(chip1After.selected, isTrue);
      expect(chip1After.onSelected, isNotNull);
    });

    testWidgets('lỗi khi chuyển màn hình tắt trạng thái bận và hiện lỗi tiếng Việt',
        (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(serverAddressProvider.notifier).change('localhost:8787');

      const screens = [
        ScreenDisplayInfo(index: 0, name: 'Màn hình #1', width: 2560, height: 1440, active: true),
        ScreenDisplayInfo(index: 1, name: 'Màn hình #2', width: 1920, height: 1080, active: false),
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
      final chip0 = tester.widget<ChoiceChip>(find.byKey(const Key('screen-select-0')));
      expect(chip0.onSelected, isNotNull);
    });

    testWidgets('chỉ có 1 màn hình hiện nút Chọn nhiều màn hình và gọi reselectScreens khi bấm',
        (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(serverAddressProvider.notifier).change('localhost:8787');

      var reselectCalled = 0;
      final reselectCompleter = Completer<ScreenStatus>();

      final repo = _FakeScreenRepository(
        initialStatus: const ScreenStatus(
          streaming: true,
          activeScreen: 0,
          screens: [
            ScreenDisplayInfo(index: 0, name: 'Màn hình #1', width: 1920, height: 1080, active: true),
          ],
        ),
        onReselectScreens: () {
          reselectCalled++;
          return reselectCompleter.future;
        },
      );
      addTearDown(repo.dispose);

      await tester.pumpWidget(_wrapApp(container, repo));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('screen-display-selector')), findsOneWidget);
      expect(find.byKey(const Key('screen-reselect-btn')), findsOneWidget);
      expect(find.text('Chọn nhiều màn hình'), findsOneWidget);
      expect(find.byKey(const Key('screen-select-0')), findsNothing);

      await tester.tap(find.byKey(const Key('screen-reselect-btn')));
      await tester.pump();
      expect(reselectCalled, 1);
      expect(find.text('Đang mở chọn màn hình trên máy chủ…'), findsOneWidget);

      reselectCompleter.complete(
        const ScreenStatus(
          streaming: true,
          activeScreen: 0,
          screens: [
            ScreenDisplayInfo(index: 0, name: 'Màn hình #1', width: 2560, height: 1440, active: true),
            ScreenDisplayInfo(index: 1, name: 'Màn hình #2', width: 1920, height: 1080, active: false),
          ],
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Đang mở chọn màn hình trên máy chủ…'), findsNothing);
      expect(find.byKey(const Key('screen-select-0')), findsOneWidget);
      expect(find.byKey(const Key('screen-select-1')), findsOneWidget);
      expect(find.text('Chọn lại'), findsOneWidget);
    });

    testWidgets('trạng thái chờ xác nhận (starting=true) có nút Hủy chờ phản hồi ngay và gỡ kẹt',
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

      expect(find.byKey(const Key('screen-starting-actions')), findsOneWidget);
      expect(find.byKey(const Key('screen-cancel-start-btn')), findsOneWidget);
      expect(find.byKey(const Key('screen-reopen-select-btn')), findsOneWidget);

      await tester.tap(find.byKey(const Key('screen-cancel-start-btn')));
      await tester.pump();

      expect(stopCalls, 1);
      expect(find.text('Đang hủy chờ…'), findsOneWidget);

      stopCompleter.complete(
        const ScreenStatus(streaming: false, starting: false),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('screen-starting-actions')), findsNothing);
      expect(find.byKey(const Key('screen-start-btn')), findsOneWidget);
      expect(find.text('Bắt đầu chia sẻ / Chọn màn hình'), findsOneWidget);
    });

    testWidgets('đổi màn hình xoá khung cũ nếu màn mới chưa kịp gửi khung, rồi vẽ khung mới khi có',
        (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(serverAddressProvider.notifier).change('localhost:8787');

      const screens = [
        ScreenDisplayInfo(index: 0, name: '1 (2560×1080)', width: 2560, height: 1080, active: true),
        ScreenDisplayInfo(index: 1, name: '0 (1920×1080)', width: 1920, height: 1080, active: false),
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
            ScreenDisplayInfo(index: 0, name: '1 (2560×1080)', width: 2560, height: 1080, active: idx == 0),
            ScreenDisplayInfo(index: 1, name: '0 (1920×1080)', width: 1920, height: 1080, active: idx == 1),
          ],
        ),
      );
      addTearDown(repo.dispose);

      await tester.pumpWidget(_wrapApp(container, repo));
      await tester.pump();
      repo.pushFrame(_validTinyPng);
      for (var i = 0; i < 3; i++) {
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      }
      await tester.pump();

      final painterBefore = tester
          .widget<CustomPaint>(find.byKey(const Key('remote-tile-custom-paint')))
          .painter! as TileCanvasPainter;
      expect(painterBefore.controller.hasImage, isTrue);

      await tester.tap(find.byKey(const Key('screen-select-1')));
      await tester.pumpAndSettle();

      // Chưa có khung mới từ màn 0 -> đã xoá khung cũ của màn 1
      expect(painterBefore.controller.hasImage, isFalse);

      // Khi màn 0 đẩy khung mới -> hiển thị bình thường
      repo.pushFrame(_validTinyPng);
      for (var i = 0; i < 3; i++) {
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      }
      await tester.pump();
      expect(painterBefore.controller.hasImage, isTrue);
    });
  });
}
