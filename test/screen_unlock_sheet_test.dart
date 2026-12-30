import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/core/state/server_address_provider.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/desktop/domain/desktop_entities.dart';
import 'package:muop_agent/features/screen/data/screen_repository_impl.dart';
import 'package:muop_agent/features/screen/domain/screen_entities.dart';
import 'package:muop_agent/features/screen/domain/screen_repository.dart';
import 'package:muop_agent/features/screen/presentation/screen_stream_screen.dart';
import 'package:muop_agent/features/screen/presentation/screen_unlock_sheet.dart';

class _RecordedSecretCall {
  const _RecordedSecretCall({required this.events, required this.secret});

  final List<Map<String, dynamic>> events;
  final bool secret;
}

class _FakeUnlockScreenRepository
    implements ScreenRepository, ScreenSecretInputRepository {
  _FakeUnlockScreenRepository({
    ScreenStatus initialStatus = const ScreenStatus(
      streaming: true,
      width: 1280,
      height: 720,
      controlAvailable: true,
      screenLocked: true,
    ),
    bool? initialRemote = true,
    this.onSendSecretInput,
    this.onFetchStatus,
  }) : _current = initialStatus,
       _isRemote = initialRemote;

  ScreenStatus _current;
  final bool? _isRemote;
  final List<String> localIps = const ['127.0.0.1', '192.168.1.50'];
  final Future<ScreenStatus> Function(
    List<Map<String, dynamic>> events,
    bool secret,
  )?
  onSendSecretInput;
  final Future<ScreenStatus> Function()? onFetchStatus;

  final List<_RecordedSecretCall> secretCalls = [];
  int fetchStatusCalls = 0;

  final StreamController<ScreenStatus> _statusCtrl =
      StreamController<ScreenStatus>.broadcast();
  final StreamController<bool> _remoteCtrl = StreamController<bool>.broadcast();
  final StreamController<ScreenFrame> _frameCtrl =
      StreamController<ScreenFrame>.broadcast();
  final StreamController<ScreenTileUpdate> _tileCtrl =
      StreamController<ScreenTileUpdate>.broadcast();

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
  void refresh() {}

  @override
  Future<List<String>> localIpAddresses() async => localIps;

  @override
  Stream<ScreenFrame> watchFrames() => _frameCtrl.stream;

  @override
  Stream<ScreenTileUpdate> watchTileStream() => _tileCtrl.stream;

  @override
  void sendInput(RemoteInputEvent event) {}

  @override
  Future<ScreenStatus> enableControl() async => _current;

  @override
  Future<ScreenStatus> selectScreen(int index) async => _current;

  @override
  Future<ScreenWindowList> fetchWindows() async =>
      const ScreenWindowList(ok: true);

  @override
  Future<ScreenStatus> selectWindow(int id) async => _current;

  @override
  Future<ScreenStatus> stopScreen() async => _current;

  @override
  Future<ScreenStatus> fetchStatus() async {
    fetchStatusCalls++;
    final handler = onFetchStatus;
    if (handler != null) {
      _current = await handler();
      return _current;
    }
    return _current;
  }

  @override
  Future<PointerAuthResult> authorizePointer({String reason = ''}) async =>
      const PointerAuthResult(ok: true, policy: PointerPolicy.allow);

  @override
  Stream<PointerBlockedEvent> get inputBlockedStream => const Stream.empty();

  @override
  String viewerUrl(String serverViewerUrl) => serverViewerUrl;

  @override
  Future<ScreenStatus> sendSecretInput(
    List<Map<String, dynamic>> events, {
    bool secret = true,
  }) async {
    secretCalls.add(
      _RecordedSecretCall(
        events: [for (final e in events) Map<String, dynamic>.from(e)],
        secret: secret,
      ),
    );
    final handler = onSendSecretInput;
    if (handler != null) {
      return handler(events, secret);
    }
    return fetchStatus();
  }
}

Widget _wrapSheet(Widget child) {
  return MaterialApp(
    theme: buildAppTheme(
      brightness: Brightness.dark,
      seedColor: const Color(0xFF4C8DFF),
    ),
    home: Scaffold(body: child),
  );
}

void main() {
  group('shouldWarnUnencryptedPinTransport', () {
    test('không cảnh báo với loopback và HTTPS', () {
      expect(shouldWarnUnencryptedPinTransport('localhost:8787'), isFalse);
      expect(
        shouldWarnUnencryptedPinTransport('http://127.0.0.1:8787'),
        isFalse,
      );
      expect(shouldWarnUnencryptedPinTransport('http://[::1]:8787'), isFalse);
      expect(
        shouldWarnUnencryptedPinTransport('https://agents.muop.vn/proxy'),
        isFalse,
      );
      expect(
        shouldWarnUnencryptedPinTransport('https://192.168.1.99:8787'),
        isFalse,
      );
      expect(shouldWarnUnencryptedPinTransport(''), isFalse);
    });

    test('cảnh báo khi địa chỉ không phải loopback và không HTTPS', () {
      expect(shouldWarnUnencryptedPinTransport('192.168.1.99:8787'), isTrue);
      expect(
        shouldWarnUnencryptedPinTransport('http://192.168.1.99:8787'),
        isTrue,
      );
      expect(shouldWarnUnencryptedPinTransport('http://10.0.0.5:8787'), isTrue);
      expect(
        shouldWarnUnencryptedPinTransport('http://macbook.local:8787'),
        isTrue,
      );
    });
  });

  group('ScreenUnlockSheet widget tests', () {
    testWidgets(
      'ô nhập ẩn ký tự, tắt gợi ý/tự sửa và cho chọn bàn phím số hoặc văn bản',
      (tester) async {
        final repo = _FakeUnlockScreenRepository();
        addTearDown(repo.dispose);

        await tester.pumpWidget(
          _wrapSheet(
            ScreenUnlockSheet(
              repository: repo,
              serverAddress: 'localhost:8787',
            ),
          ),
        );

        final fieldFinder = find.byKey(const Key('screen-unlock-pin-field'));
        var field = tester.widget<TextField>(fieldFinder);
        expect(field.obscureText, isTrue);
        expect(field.enableSuggestions, isFalse);
        expect(field.autocorrect, isFalse);
        expect(field.enableIMEPersonalizedLearning, isFalse);
        expect(field.keyboardType, TextInputType.number);

        await tester.tap(find.byKey(const Key('screen-unlock-mode-text')));
        await tester.pump();
        field = tester.widget<TextField>(fieldFinder);
        expect(field.keyboardType, TextInputType.text);

        await tester.tap(find.byKey(const Key('screen-unlock-mode-number')));
        await tester.pump();
        field = tester.widget<TextField>(fieldFinder);
        expect(field.keyboardType, TextInputType.number);
      },
    );

    testWidgets(
      'nhãn bận hiện ngay khi bấm, khóa nút chống bấm đúp, gửi đúng thứ tự với secret:true và xóa ô nhập ngay sau khi gửi',
      (tester) async {
        final completer = Completer<ScreenStatus>();
        final repo = _FakeUnlockScreenRepository(
          onSendSecretInput: (_, _) => completer.future,
        );
        addTearDown(() {
          if (!completer.isCompleted) completer.complete(repo.current);
          repo.dispose();
        });

        await tester.pumpWidget(
          _wrapSheet(
            ScreenUnlockSheet(
              repository: repo,
              serverAddress: '192.168.1.99:8787',
            ),
          ),
        );

        final fieldFinder = find.byKey(const Key('screen-unlock-pin-field'));
        final submitFinder = find.byKey(const Key('screen-unlock-submit-btn'));

        await tester.enterText(fieldFinder, '2580');
        await tester.pump();

        // Quy tắc 00.1 & 00.6: bấm xong phản hồi bận ngay trong 1 khung hình và khóa nút
        await tester.tap(submitFinder);
        await tester.pump();

        expect(find.text('Đang mở khóa…'), findsOneWidget);
        expect(find.byType(ThrottledSpinner), findsOneWidget);
        expect(
          tester.widget<ButtonStyleButton>(submitFinder).onPressed,
          isNull,
        );
        expect(tester.widget<TextField>(fieldFinder).enabled, isFalse);

        // Bấm thêm lần nữa khi đang gửi không được gửi trùng
        await tester.tap(submitFinder, warnIfMissed: false);
        await tester.pump();
        expect(repo.secretCalls.length, 1);

        // Kiểm tra chuỗi sự kiện gửi đúng thứ tự với secret: true
        final call = repo.secretCalls.single;
        expect(call.secret, isTrue);
        expect(call.events, [
          {'type': 'key_down', 'key': 'Space'},
          {'type': 'key_up', 'key': 'Space', 'delayMs': 300},
          {'type': 'key_down', 'key': 'Backspace'},
          {'type': 'key_up', 'key': 'Backspace'},
          {'type': 'text', 'text': '2'},
          {'type': 'text', 'text': '5'},
          {'type': 'text', 'text': '8'},
          {'type': 'text', 'text': '0'},
          {'type': 'key_down', 'key': 'Enter'},
          {'type': 'key_up', 'key': 'Enter'},
        ]);

        // Máy chủ xác nhận xong -> xóa ô nhập NGAY và mở khóa nút
        completer.complete(repo.current);
        await tester.pumpAndSettle();

        final fieldAfter = tester.widget<TextField>(fieldFinder);
        expect(fieldAfter.controller!.text, isEmpty);
        expect(fieldAfter.enabled, isTrue);
        expect(find.text('Mở khóa'), findsOneWidget);
        expect(
          tester.widget<ButtonStyleButton>(submitFinder).onPressed,
          isNotNull,
        );
        expect(find.byKey(const Key('screen-unlock-success')), findsOneWidget);
      },
    );

    testWidgets('Space chờ 300 ms rồi xóa một khoảng trắng trước khi nhập mã', (
      tester,
    ) async {
      final repo = _FakeUnlockScreenRepository();
      addTearDown(repo.dispose);

      await tester.pumpWidget(
        _wrapSheet(
          ScreenUnlockSheet(repository: repo, serverAddress: 'localhost:8787'),
        ),
      );

      expect(find.text('Escape'), findsNothing);
      expect(find.text('Đánh thức:'), findsNothing);
      await tester.tap(find.byKey(const Key('screen-unlock-mode-text')));
      await tester.pump();

      await tester.enterText(
        find.byKey(const Key('screen-unlock-pin-field')),
        'ab',
      );
      await tester.tap(find.byKey(const Key('screen-unlock-submit-btn')));
      await tester.pumpAndSettle();

      expect(repo.secretCalls.length, 1);
      expect(repo.secretCalls.single.secret, isTrue);
      expect(repo.secretCalls.single.events, [
        {'type': 'key_down', 'key': 'Space'},
        {'type': 'key_up', 'key': 'Space', 'delayMs': 300},
        {'type': 'key_down', 'key': 'Backspace'},
        {'type': 'key_up', 'key': 'Backspace'},
        {'type': 'text', 'text': 'a'},
        {'type': 'text', 'text': 'b'},
        {'type': 'key_down', 'key': 'Enter'},
        {'type': 'key_up', 'key': 'Enter'},
      ]);
    });

    testWidgets(
      'khi lỗi hoặc timeout: xóa ô nhập ngay, hiện lỗi tiếng Việt, mở khóa nút và đối soát trạng thái',
      (tester) async {
        ScreenStatus? reconciledStatus;
        final repo = _FakeUnlockScreenRepository(
          onSendSecretInput: (_, _) async => throw StateError(
            'Chưa bật quyền điều khiển bàn phím trên máy chủ.',
          ),
          onFetchStatus: () async => const ScreenStatus(
            streaming: true,
            width: 1920,
            height: 1080,
            controlAvailable: false,
          ),
        );
        addTearDown(repo.dispose);

        await tester.pumpWidget(
          _wrapSheet(
            ScreenUnlockSheet(
              repository: repo,
              serverAddress: '192.168.1.99:8787',
              onStatusUpdated: (s) => reconciledStatus = s,
            ),
          ),
        );

        final fieldFinder = find.byKey(const Key('screen-unlock-pin-field'));
        final submitFinder = find.byKey(const Key('screen-unlock-submit-btn'));

        await tester.enterText(fieldFinder, '9999');
        await tester.tap(submitFinder);
        await tester.pumpAndSettle();

        expect(tester.widget<TextField>(fieldFinder).controller!.text, isEmpty);
        expect(find.byKey(const Key('screen-unlock-error')), findsOneWidget);
        expect(
          find.text('Chưa bật quyền điều khiển bàn phím trên máy chủ.'),
          findsOneWidget,
        );
        expect(
          tester.widget<ButtonStyleButton>(submitFinder).onPressed,
          isNotNull,
        );
        expect(repo.fetchStatusCalls, 1);
        expect(reconciledStatus?.controlAvailable, isFalse);

        // Kiểm tra thêm trường hợp TimeoutException
        final timeoutRepo = _FakeUnlockScreenRepository(
          onSendSecretInput: (_, _) async => throw TimeoutException('timeout'),
        );
        addTearDown(timeoutRepo.dispose);

        await tester.pumpWidget(
          _wrapSheet(
            ScreenUnlockSheet(
              repository: timeoutRepo,
              serverAddress: '192.168.1.99:8787',
            ),
          ),
        );

        await tester.enterText(fieldFinder, '1357');
        await tester.tap(submitFinder);
        await tester.pumpAndSettle();

        expect(tester.widget<TextField>(fieldFinder).controller!.text, isEmpty);
        expect(
          find.text('Hết thời gian chờ gửi mã mở khóa tới máy chủ.'),
          findsOneWidget,
        );
        expect(
          tester.widget<ButtonStyleButton>(submitFinder).onPressed,
          isNotNull,
        );
        expect(timeoutRepo.fetchStatusCalls, 1);
      },
    );

    testWidgets(
      'cảnh báo bảo mật hiện khi không phải loopback/HTTPS và ẩn khi loopback hoặc HTTPS',
      (tester) async {
        final repo = _FakeUnlockScreenRepository();
        addTearDown(repo.dispose);

        // LAN HTTP -> hiện cảnh báo đúng nguyên văn
        await tester.pumpWidget(
          _wrapSheet(
            ScreenUnlockSheet(
              repository: repo,
              serverAddress: '192.168.1.99:8787',
            ),
          ),
        );
        expect(
          find.byKey(const Key('screen-unlock-security-warning')),
          findsOneWidget,
        );
        expect(find.text(kUnencryptedPinWarningMessage), findsOneWidget);

        // Loopback -> ẩn cảnh báo
        await tester.pumpWidget(
          _wrapSheet(
            ScreenUnlockSheet(
              repository: repo,
              serverAddress: 'http://127.0.0.1:8787',
            ),
          ),
        );
        expect(
          find.byKey(const Key('screen-unlock-security-warning')),
          findsNothing,
        );

        // HTTPS -> ẩn cảnh báo
        await tester.pumpWidget(
          _wrapSheet(
            ScreenUnlockSheet(
              repository: repo,
              serverAddress: 'https://agents.muop.vn/proxy',
            ),
          ),
        );
        expect(
          find.byKey(const Key('screen-unlock-security-warning')),
          findsNothing,
        );
      },
    );

    testWidgets(
      'nút remote-unlock-btn trên RemoteKeyboardBar mở ScreenUnlockSheet từ ScreenStreamScreen',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container
            .read(serverAddressProvider.notifier)
            .change('192.168.1.99:8787');

        final repo = _FakeUnlockScreenRepository();
        addTearDown(repo.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: buildAppTheme(
                brightness: Brightness.dark,
                seedColor: const Color(0xFF4C8DFF),
              ),
              home: ScreenStreamScreen(repository: repo),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Bật điều khiển rồi mở thanh bàn phím
        await tester.tap(find.byKey(const Key('remote-control-toggle-btn')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('remote-keyboard-toggle-btn')));
        await tester.pumpAndSettle();

        final unlockBtn = find.byKey(const Key('remote-unlock-btn'));
        expect(unlockBtn, findsOneWidget);
        expect(find.byTooltip('Nhập mã mở khóa'), findsOneWidget);

        await tester.tap(unlockBtn);
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('screen-unlock-sheet')), findsOneWidget);
        expect(find.text(kUnencryptedPinWarningMessage), findsOneWidget);

        await tester.enterText(
          find.byKey(const Key('screen-unlock-pin-field')),
          '4321',
        );
        await tester.tap(find.byKey(const Key('screen-unlock-submit-btn')));
        await tester.pumpAndSettle();

        expect(repo.secretCalls.length, 1);
        expect(repo.secretCalls.single.secret, isTrue);
        expect(repo.secretCalls.single.events.first, {
          'type': 'key_down',
          'key': 'Space',
        });
        expect(repo.secretCalls.single.events.last, {
          'type': 'key_up',
          'key': 'Enter',
        });
      },
    );

    testWidgets(
      'nút screen-unlock-btn hiện ở banner khi stream live từ máy khác mà không cần bật chuột/bàn phím và bấm mở sheet',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container
            .read(serverAddressProvider.notifier)
            .change('192.168.1.99:8787');

        final repo = _FakeUnlockScreenRepository(
          initialStatus: const ScreenStatus(
            streaming: true,
            width: 1280,
            height: 720,
            controlAvailable: true,
            screenLocked: true,
          ),
          initialRemote: true,
        );
        addTearDown(repo.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: buildAppTheme(
                brightness: Brightness.dark,
                seedColor: const Color(0xFF4C8DFF),
              ),
              home: ScreenStreamScreen(repository: repo),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Chưa bật điều khiển chuột, chưa mở thanh bàn phím
        expect(find.byKey(const Key('remote-unlock-btn')), findsNothing);
        expect(find.byKey(const Key('remote-keyboard-bar')), findsNothing);

        final bannerUnlockBtn = find.byKey(const Key('screen-unlock-btn'));
        expect(bannerUnlockBtn, findsOneWidget);
        expect(find.byTooltip('Nhập mã mở khóa màn hình'), findsOneWidget);
        expect(tester.widget<IconButton>(bannerUnlockBtn).onPressed, isNotNull);

        await tester.tap(bannerUnlockBtn);
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('screen-unlock-sheet')), findsOneWidget);
      },
    );

    testWidgets(
      'nút screen-unlock-btn vẫn hiện và bấm được khi controlAvailable=false, kèm controlError trong tooltip',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container
            .read(serverAddressProvider.notifier)
            .change('192.168.1.99:8787');

        final repo = _FakeUnlockScreenRepository(
          initialStatus: const ScreenStatus(
            streaming: true,
            width: 1280,
            height: 720,
            controlAvailable: false,
            controlError: 'Phiên điều khiển chưa bật',
            screenLocked: true,
          ),
          initialRemote: true,
        );
        addTearDown(repo.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: buildAppTheme(
                brightness: Brightness.dark,
                seedColor: const Color(0xFF4C8DFF),
              ),
              home: ScreenStreamScreen(repository: repo),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final bannerUnlockBtn = find.byKey(const Key('screen-unlock-btn'));
        expect(bannerUnlockBtn, findsOneWidget);
        final iconBtn = tester.widget<IconButton>(bannerUnlockBtn);
        expect(iconBtn.onPressed, isNotNull);
        expect(iconBtn.tooltip, contains('Nhập mã mở khóa màn hình'));
        expect(iconBtn.tooltip, contains('Phiên điều khiển chưa bật'));

        await tester.tap(bannerUnlockBtn);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('screen-unlock-sheet')), findsOneWidget);
      },
    );

    testWidgets('nút screen-unlock-btn bị khóa khi starting=true', (
      tester,
    ) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container
          .read(serverAddressProvider.notifier)
          .change('192.168.1.99:8787');

      final repo = _FakeUnlockScreenRepository(
        initialStatus: const ScreenStatus(
          streaming: true,
          starting: true,
          width: 1280,
          height: 720,
          controlAvailable: true,
          screenLocked: true,
        ),
        initialRemote: true,
      );
      addTearDown(repo.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: buildAppTheme(
              brightness: Brightness.dark,
              seedColor: const Color(0xFF4C8DFF),
            ),
            home: ScreenStreamScreen(repository: repo),
          ),
        ),
      );
      await tester.pump();

      final bannerUnlockBtn = find.byKey(const Key('screen-unlock-btn'));
      expect(bannerUnlockBtn, findsOneWidget);
      expect(tester.widget<IconButton>(bannerUnlockBtn).onPressed, isNull);
    });

    testWidgets(
      'nút mở khóa hiện khi stream tắt, vẫn ẩn khi kết nối máy cục bộ',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container
            .read(serverAddressProvider.notifier)
            .change('192.168.1.99:8787');

        final offlineRepo = _FakeUnlockScreenRepository(
          initialStatus: const ScreenStatus(
            streaming: false,
            screenLocked: true,
          ),
          initialRemote: true,
        );
        addTearDown(offlineRepo.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: buildAppTheme(
                brightness: Brightness.dark,
                seedColor: const Color(0xFF4C8DFF),
              ),
              home: ScreenStreamScreen(repository: offlineRepo),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final unlock = find.byKey(const Key('screen-unlock-btn'));
        expect(unlock, findsOneWidget);
        await tester.tap(unlock);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('screen-unlock-sheet')), findsOneWidget);
        await tester.tap(find.byKey(const Key('screen-unlock-close-btn')));
        await tester.pumpAndSettle();
        // Máy cục bộ (localhost) kể cả khi live -> ẩn nút mở khóa
        container.read(serverAddressProvider.notifier).change('localhost:8787');
        final localRepo = _FakeUnlockScreenRepository(
          initialStatus: const ScreenStatus(
            streaming: true,
            controlAvailable: true,
            screenLocked: true,
          ),
          initialRemote: false,
        );
        addTearDown(localRepo.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: buildAppTheme(
                brightness: Brightness.dark,
                seedColor: const Color(0xFF4C8DFF),
              ),
              home: ScreenStreamScreen(repository: localRepo),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('screen-unlock-btn')), findsNothing);
      },
    );

    testWidgets(
      'chế độ toàn màn hình có nút fullscreen-unlock không phụ thuộc _controlActive và bấm mở sheet',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container
            .read(serverAddressProvider.notifier)
            .change('192.168.1.99:8787');

        final repo = _FakeUnlockScreenRepository(
          initialStatus: const ScreenStatus(
            streaming: true,
            width: 1280,
            height: 720,
            controlAvailable: false,
            controlError: 'Chưa bật quyền điều khiển',
            screenLocked: true,
          ),
          initialRemote: true,
        );
        addTearDown(repo.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: buildAppTheme(
                brightness: Brightness.dark,
                seedColor: const Color(0xFF4C8DFF),
              ),
              home: ScreenStreamScreen(repository: repo),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('screen-zoom-btn')));
        await tester.pumpAndSettle();

        final fsUnlockBtn = find.byKey(const Key('fullscreen-unlock'));
        expect(fsUnlockBtn, findsOneWidget);
        final iconBtn = tester.widget<IconButton>(fsUnlockBtn);
        expect(iconBtn.onPressed, isNotNull);
        expect(iconBtn.tooltip, contains('Nhập mã mở khóa màn hình'));
        expect(iconBtn.tooltip, contains('Chưa bật quyền điều khiển'));

        await tester.tap(fsUnlockBtn);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('screen-unlock-sheet')), findsOneWidget);
      },
    );

    testWidgets(
      'ẩn toàn bộ nút mở khóa khi máy chưa khóa (screenLocked=false) và tự hiện/ẩn theo sự kiện screen:status',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container
            .read(serverAddressProvider.notifier)
            .change('192.168.1.99:8787');

        final repo = _FakeUnlockScreenRepository(
          initialStatus: const ScreenStatus(
            streaming: true,
            width: 1280,
            height: 720,
            controlAvailable: true,
            screenLocked: false,
          ),
          initialRemote: true,
        );
        addTearDown(repo.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: buildAppTheme(
                brightness: Brightness.dark,
                seedColor: const Color(0xFF4C8DFF),
              ),
              home: ScreenStreamScreen(repository: repo),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Chưa khóa -> ẩn nút mở khóa trên banner và thanh bàn phím
        expect(find.byKey(const Key('screen-unlock-btn')), findsNothing);
        await tester.tap(find.byKey(const Key('remote-control-toggle-btn')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('remote-keyboard-toggle-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('remote-unlock-btn')), findsNothing);

        // Server phát screenLocked=true -> tự hiện nút mở khóa
        repo._statusCtrl.add(
          const ScreenStatus(
            streaming: true,
            width: 1280,
            height: 720,
            controlAvailable: true,
            screenLocked: true,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('screen-unlock-btn')), findsOneWidget);
        expect(find.byKey(const Key('remote-unlock-btn')), findsOneWidget);

        // Server phát screenLocked=false -> tự ẩn lại
        repo._statusCtrl.add(
          const ScreenStatus(
            streaming: true,
            width: 1280,
            height: 720,
            controlAvailable: true,
            screenLocked: false,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('screen-unlock-btn')), findsNothing);
        expect(find.byKey(const Key('remote-unlock-btn')), findsNothing);
      },
    );
  });

  group(
    'ScreenRepositoryImpl.sendSecretInput (socket screen:secret-input)',
    () {
      Future<
        ({
          _FakeSocketGateway gateway,
          ScreenRepositoryImpl repo,
          List<String> paths,
          void Function(Map<String, dynamic>) setStatus,
        })
      >
      setupRepo() async {
        final prevOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = prevOverrides);

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final paths = <String>[];
        var statusPayload = <String, dynamic>{
          'streaming': true,
          'width': 1920,
          'height': 1080,
          'controlAvailable': true,
        };
        unawaited(() async {
          await for (final req in server) {
            paths.add('${req.method} ${req.uri.path}');
            if (req.uri.path == '/api/screen/status') {
              req.response
                ..statusCode = HttpStatus.ok
                ..headers.contentType = ContentType.json
                ..write(jsonEncode(statusPayload));
            } else {
              req.response.statusCode = HttpStatus.forbidden;
            }
            await req.response.close();
          }
        }());
        final gateway = _FakeSocketGateway();
        addTearDown(gateway.closeAll);
        final repo = ScreenRepositoryImpl(
          gateway,
          baseUrlOf: () => 'http://127.0.0.1:${server.port}',
        );
        return (
          gateway: gateway,
          repo: repo,
          paths: paths,
          setStatus: (next) => statusPayload = next,
        );
      }

      test('máy đã mở khóa hoặc thiếu kênh thì không truyền mã', () async {
        final ctx = await setupRepo();
        ctx.gateway.onEmitWithAck = (event, data) async => {
          'ok': false,
          'error': 'Chưa có kênh điều khiển',
        };
        await expectLater(
          ctx.repo.sendSecretInput(buildUnlockPinEvents('2580')),
          throwsStateError,
        );
        expect(ctx.gateway.ackCalls.single.event, 'screen:unlock-check');
        expect(ctx.gateway.ackCalls.single.data, isEmpty);
        expect(ctx.paths, ['GET /api/screen/status']);
      });

      test('không báo mở khóa khi chỉ có xác nhận nhận phím', () async {
        final ctx = await setupRepo();
        ctx.gateway.onEmitWithAck = (event, data) async => {'ok': true};
        await expectLater(
          ctx.repo.sendSecretInput(buildUnlockPinEvents('2580')),
          throwsStateError,
        );
        expect(ctx.gateway.ackCalls, hasLength(2));
      });

      test('ack thành công: gửi đúng payload events và đối soát GET /api/screen/status', () async {
        final ctx = await setupRepo();
        ctx.gateway.onEmitWithAck = (event, data) async {
          return {
            'ok': true,
            'unlocked': true,
            'error': '',
            'status': {
              'streaming': true,
              'width': 1280,
              'height': 720,
              'controlAvailable': true,
            },
          };
        };
        ctx.setStatus({
          'streaming': true,
          'width': 1920,
          'height': 1080,
          'controlAvailable': true,
        });

        final events = buildUnlockPinEvents('2580');
        final result = await ctx.repo.sendSecretInput(events);

        expect(ctx.gateway.ackCalls, hasLength(2));
        expect(ctx.gateway.ackCalls.first.event, 'screen:unlock-check');
        expect(ctx.gateway.ackCalls.first.data, isEmpty);
        expect(ctx.gateway.ackCalls.last.event, 'screen:secret-input');
        expect(ctx.gateway.ackCalls.last.data, {'events': events});
        expect(
          (ctx.gateway.ackCalls.last.data as Map).containsKey('secret'),
          isFalse,
        );
        expect(ctx.paths, ['GET /api/screen/status']);
        expect(result.width, 1920);
        expect(result.height, 1080);
        expect(ctx.repo.current.width, 1920);
      });

      test('ack lỗi: ném lỗi tiếng Việt, không lộ phím và vẫn đối soát GET /api/screen/status', () async {
        final ctx = await setupRepo();
        ctx.gateway.onEmitWithAck = (event, data) async {
          return {
            'ok': false,
            'error':
                'Chỉ hỗ trợ điều khiển từ xa khi kết nối từ thiết bị khác.',
            'status': {
              'streaming': true,
              'width': 1280,
              'height': 720,
              'controlAvailable': false,
            },
          };
        };
        ctx.setStatus({
          'streaming': true,
          'width': 1600,
          'height': 900,
          'controlAvailable': false,
        });

        await expectLater(
          () => ctx.repo.sendSecretInput(buildUnlockPinEvents('7410')),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(
                equals(
                  'Chỉ hỗ trợ điều khiển từ xa khi kết nối từ thiết bị khác.',
                ),
                isNot(contains('7410')),
              ),
            ),
          ),
        );
        expect(ctx.paths, ['GET /api/screen/status']);
        expect(ctx.repo.current.width, 1600);
        expect(ctx.repo.current.controlAvailable, isFalse);
      });

      test('ack sai định dạng: ném lỗi tiếng Việt và vẫn đối soát GET /api/screen/status', () async {
        final ctx = await setupRepo();
        ctx.gateway.onEmitWithAck = (event, data) async => 'invalid';

        await expectLater(
          () => ctx.repo.sendSecretInput(buildUnlockPinEvents('1234')),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              equals('Phản hồi gửi mã mở khóa từ máy chủ không hợp lệ.'),
            ),
          ),
        );
        expect(ctx.paths, ['GET /api/screen/status']);
      });

      test('timeout: ném lỗi tiếng Việt nêu khả năng máy chủ bản cũ, không lộ phím và vẫn đối soát GET /api/screen/status', () async {
        final ctx = await setupRepo();
        ctx.gateway.onEmitWithAck = (event, data) async {
          throw TimeoutException('socket timeout 9876');
        };
        ctx.setStatus({
          'streaming': true,
          'width': 1440,
          'height': 900,
          'controlAvailable': true,
        });

        await expectLater(
          () => ctx.repo.sendSecretInput(buildUnlockPinEvents('9876')),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(
                equals(
                  'Máy chủ không phản hồi. Có thể máy chủ đang chạy bản cũ chưa hỗ trợ nhập mã mở khóa, hãy cập nhật máy chủ.',
                ),
                contains('bản cũ'),
                isNot(contains('9876')),
              ),
            ),
          ),
        );
        expect(ctx.paths, ['GET /api/screen/status']);
        expect(ctx.repo.current.width, 1440);
      });

      test('ngoại lệ socket thô: ẩn nội dung nhạy cảm bằng lỗi tiếng Việt và vẫn đối soát', () async {
        final ctx = await setupRepo();
        ctx.gateway.onEmitWithAck = (event, data) async {
          throw Exception('raw payload leaked 6543');
        };

        await expectLater(
          () => ctx.repo.sendSecretInput(buildUnlockPinEvents('6543')),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(
                equals('Không kết nối được tới máy chủ để gửi mã mở khóa.'),
                isNot(contains('6543')),
              ),
            ),
          ),
        );
        expect(ctx.paths, ['GET /api/screen/status']);
      });
    },
  );
}

class _RecordedAckCall {
  const _RecordedAckCall(this.event, this.data);

  final String event;
  final dynamic data;
}

class _FakeSocketGateway extends SocketGateway {
  final Map<String, StreamController<dynamic>> _controllers = {};
  final List<_RecordedAckCall> ackCalls = [];
  Future<dynamic> Function(String event, dynamic data)? onEmitWithAck;

  @override
  Stream<dynamic> on(String event) {
    return _controllers
        .putIfAbsent(event, () => StreamController<dynamic>.broadcast())
        .stream;
  }

  @override
  Future<dynamic> emitWithAck(String event, dynamic data) {
    ackCalls.add(_RecordedAckCall(event, data));
    final handler = onEmitWithAck;
    if (handler != null) {
      return handler(event, data);
    }
    return Future<dynamic>.value({'ok': true, 'error': ''});
  }

  void closeAll() {
    for (final ctrl in _controllers.values) {
      if (!ctrl.isClosed) ctrl.close();
    }
    _controllers.clear();
  }
}
