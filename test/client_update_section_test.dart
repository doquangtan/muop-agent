import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/update/domain/update_entities.dart';
import 'package:muop_agent/features/update/domain/update_repository.dart';
import 'package:muop_agent/features/update/presentation/client_update_section.dart';

const _addr = 'http://127.0.0.1:8787';

UpdateStatus _status({
  String? mobileLatest = '1.2.0-30',
  String? apkUrl =
      'https://agents.muop.vn/assets/downloads/muop-agent-1.2.0-30.apk',
  String notes = 'Có gì mới',
  String currentVersion = '1.2.0-30',
  String? linuxUiUrl = 'https://agents.muop.vn/assets/downloads/muop-agent-ui_1.2.0-30_amd64.deb',
  String? macosPkgUrl =
      'https://agents.muop.vn/assets/downloads/muop-agent-macos-1.2.0-30.pkg',
  bool serverHasUi = true,
}) => UpdateStatus(
  ok: true,
  currentVersion: currentVersion,
  state: UpdatePhase.idle,
  latestVersion: currentVersion,
  components: UpdateComponents(server: true, ui: serverHasUi),
  installCommand: 'curl -fsSL https://agents.muop.vn/install.sh | sh',
  client: ClientRelease(
    latestVersion: mobileLatest,
    notes: notes,
    apkUrl: apkUrl,
    linuxUiUrl: linuxUiUrl,
    macosPkgUrl: macosPkgUrl,
  ),
);

class _FakeRepo implements UpdateRepository {
  _FakeRepo(this.current, {this.afterCheck});

  UpdateStatus current;
  UpdateStatus? afterCheck;
  final calls = <String>[];
  Completer<UpdateStatus>? checkGate;
  final _ctrl = StreamController<UpdateStatus>.broadcast(sync: true);

  @override
  UpdateStatus? statusFor(String serverAddress) => null;
  @override
  Stream<UpdateStatus> get statusStream => _ctrl.stream;
  @override
  bool get isSocketConnected => true;
  @override
  Stream<bool> get socketConnectedStream => const Stream<bool>.empty();
  @override
  Future<UpdateStatus> fetchStatus(String serverAddress) async {
    calls.add('fetchStatus');
    return current;
  }

  @override
  Future<UpdateStatus> checkUpdate(String serverAddress) async {
    calls.add('checkUpdate');
    if (checkGate != null) await checkGate!.future;
    if (afterCheck != null) current = afterCheck!;
    return current;
  }

  @override
  Future<UpdateStatus> downloadUpdate(String serverAddress) =>
      throw UnimplementedError();
  @override
  Future<UpdateStatus> cancelUpdate(String serverAddress) =>
      throw UnimplementedError();
  @override
  Future<UpdateApplyResult> applyUpdate(
    String serverAddress, {
    String? password,
    bool savePassword = false,
    bool force = false,
  }) => throw UnimplementedError();
  @override
  Future<UpdateConfigResult> fetchConfig(String serverAddress) =>
      throw UnimplementedError();
  @override
  Future<UpdateConfigResult> saveConfig(
    String serverAddress,
    UpdateConfig config,
  ) => throw UnimplementedError();
}

Future<void> _pump(
  WidgetTester tester,
  _FakeRepo repo, {
  String appVersion = '1.1.26-26',
  TargetPlatform platform = TargetPlatform.android,
  Future<bool> Function(Uri uri)? urlLauncher,
  Size size = const Size(360, 640),
  String serverAddress = _addr,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
  await tester.pumpWidget(
    MediaQuery(
      data: MediaQueryData(size: size, disableAnimations: true),
      child: MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF252932),
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: ListView(
            padding: const EdgeInsets.all(12),
            children: [
              ClientUpdateSection(
                serverAddress: serverAddress,
                repository: repo,
                appVersionLoader: () async => appVersion,
                urlLauncher: urlLauncher,
                platformOverride: platform,
                isWebOverride: false,
              ),
            ],
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
}

void main() {
  test('isClientUpdateAvailable so phiên bản app với bản di động', () {
    const r = ClientRelease(latestVersion: '1.2.0-30');
    expect(isClientUpdateAvailable('1.1.26-26', r), isTrue);
    expect(isClientUpdateAvailable('1.2.0-30', r), isFalse);
    expect(isClientUpdateAvailable('1.2.0-31', r), isFalse);
    expect(isClientUpdateAvailable('1.2.0-29', r), isTrue);
    expect(isClientUpdateAvailable(null, r), isFalse);
    expect(isClientUpdateAvailable('1.1.0', const ClientRelease()), isFalse);
  });

  test('UpdateStatus.fromJson đọc khối mobile, thiếu thì rỗng', () {
    final withMobile = UpdateStatus.fromJson({
      'ok': true,
      'mobile': {
        'latestVersion': '1.2.0-30',
        'notes': 'n',
        'apkUrl': 'https://x/y.apk',
      },
    });
    expect(withMobile.client.latestVersion, '1.2.0-30');
    expect(withMobile.client.apkUrl, 'https://x/y.apk');
    expect(UpdateStatus.fromJson({'ok': true}).client.hasVersion, isFalse);
  });

  testWidgets('Android có bản mới: hiện hai nút, mở đúng APK và Google Play', (
    tester,
  ) async {
    final repo = _FakeRepo(_status());
    final launched = <Uri>[];
    await _pump(
      tester,
      repo,
      urlLauncher: (u) async {
        launched.add(u);
        return true;
      },
    );
    expect(find.text('Có bản mới 1.2.0-30'), findsOneWidget);
    expect(find.byKey(const ValueKey('client-update-apk-btn')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('client-update-play-btn')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('client-update-apk-btn')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('client-update-play-btn')));
    await tester.pump();
    expect(launched.map((u) => u.toString()), [
      'https://agents.muop.vn/assets/downloads/muop-agent-1.2.0-30.apk',
      'https://play.google.com/store/apps/details?id=vn.muop.agents',
    ]);
  });

  testWidgets('không có APK trong manifest: khóa nút APK, vẫn mở Google Play', (
    tester,
  ) async {
    await _pump(tester, _FakeRepo(_status(apkUrl: null)));
    final apk = tester.widget<FilledButton>(
      find.byKey(const ValueKey('client-update-apk-btn')),
    );
    expect(apk.onPressed, isNull);
    expect(
      find.byKey(const ValueKey('client-update-no-apk-note')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('client-update-play-btn')),
      findsOneWidget,
    );
  });

  testWidgets('đã mới nhất và chưa có thông tin đều có chữ tiếng Việt', (
    tester,
  ) async {
    await _pump(tester, _FakeRepo(_status()), appVersion: '1.2.0-30');
    expect(
      find.byKey(const ValueKey('client-update-uptodate')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('client-update-apk-btn')), findsNothing);

    await _pump(tester, _FakeRepo(_status(mobileLatest: null)));
    expect(find.byKey(const ValueKey('client-update-unknown')), findsOneWidget);
  });

  testWidgets(
    'bấm Kiểm tra: hiện bận ngay, chỉ đổi khi máy chủ trả lời, rồi đối soát',
    (tester) async {
      final repo = _FakeRepo(
        _status(mobileLatest: '1.1.26-26'),
        afterCheck: _status(),
      )..checkGate = Completer<UpdateStatus>();
      await _pump(tester, repo);
      expect(
        find.byKey(const ValueKey('client-update-uptodate')),
        findsOneWidget,
      );
      repo.calls.clear();

      await tester.tap(find.byKey(const ValueKey('client-update-check-btn')));
      await tester.pump();
      expect(find.text('Đang kiểm tra…'), findsOneWidget);
      // Chưa có phản hồi: dữ liệu giữ nguyên, không cập nhật lạc quan
      expect(
        find.byKey(const ValueKey('client-update-available')),
        findsNothing,
      );

      repo.checkGate!.complete(_status());
      await tester.pump();
      await tester.pump();
      expect(
        find.byKey(const ValueKey('client-update-available')),
        findsOneWidget,
      );
      expect(find.text('Kiểm tra ngay'), findsOneWidget);
      expect(repo.calls, ['checkUpdate', 'fetchStatus']);
    },
  );

  testWidgets('Google Play không mở được: báo lỗi, không kẹt', (tester) async {
    await _pump(tester, _FakeRepo(_status()), urlLauncher: (_) async => false);
    await tester.tap(find.byKey(const ValueKey('client-update-play-btn')));
    await tester.pump();
    expect(find.text('Không mở được Google Play.'), findsOneWidget);
  });

  testWidgets(
    'iOS: chỉ báo có bản mới, không có nút APK/Play; nền tảng khác không hiện',
    (tester) async {
      await _pump(tester, _FakeRepo(_status()), platform: TargetPlatform.iOS);
      expect(find.text('Có bản mới 1.2.0-30'), findsOneWidget);
      expect(find.byKey(const ValueKey('client-update-apk-btn')), findsNothing);
      expect(
        find.byKey(const ValueKey('client-update-play-btn')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('client-update-ios-note')),
        findsOneWidget,
      );

      await _pump(
        tester,
        _FakeRepo(_status()),
        platform: TargetPlatform.windows,
      );
      expect(find.byKey(const ValueKey('client-update-card')), findsNothing);
    },
  );

  testWidgets(
    'Linux client tới máy chủ khác: tải .deb giao diện và sao chép lệnh cài',
    (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      final launched = <Uri>[];
      await _pump(
        tester,
        _FakeRepo(_status()),
        platform: TargetPlatform.linux,
        serverAddress: 'http://192.168.1.50:8787',
        urlLauncher: (u) async {
          launched.add(u);
          return true;
        },
      );
      expect(find.byKey(const ValueKey('client-update-apk-btn')), findsNothing);
      expect(
        find.byKey(const ValueKey('client-update-with-server-note')),
        findsNothing,
      );
      await tester.tap(find.byKey(const ValueKey('client-update-pkg-btn')));
      await tester.pump();
      expect(
        launched.single.toString(),
        endsWith('muop-agent-ui_1.2.0-30_amd64.deb'),
      );
      expect(
        find.byKey(const ValueKey('client-update-install-command')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey('client-update-copy-command-btn')),
      );
      await tester.pump();
      expect(find.text('Đã sao chép'), findsOneWidget);
      expect(copied, 'curl -fsSL https://agents.muop.vn/install.sh | sh');
      await tester.pump(const Duration(seconds: 3));
    },
  );

  testWidgets('macOS client tới máy chủ khác: mở gói .pkg', (tester) async {
    final launched = <Uri>[];
    await _pump(
      tester,
      _FakeRepo(_status()),
      platform: TargetPlatform.macOS,
      serverAddress: 'agents.muop.vn:8787',
      urlLauncher: (u) async {
        launched.add(u);
        return true;
      },
    );
    await tester.tap(find.byKey(const ValueKey('client-update-pkg-btn')));
    await tester.pump();
    expect(
      launched.single.toString(),
      endsWith('muop-agent-macos-1.2.0-30.pkg'),
    );
  });

  testWidgets(
    'desktop cùng máy chủ (localhost, có giao diện): chỉ ghi chú, không nút tải',
    (tester) async {
      await _pump(
        tester,
        _FakeRepo(_status()),
        platform: TargetPlatform.linux,
        serverAddress: 'http://127.0.0.1:8787',
      );
      expect(
        find.byKey(const ValueKey('client-update-with-server-note')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('client-update-pkg-btn')), findsNothing);

      // localhost nhưng máy chủ không cài giao diện: app là client độc lập, vẫn có nút tải
      await _pump(
        tester,
        _FakeRepo(_status(serverHasUi: false)),
        platform: TargetPlatform.linux,
        serverAddress: 'http://localhost:8787',
      );
      expect(
        find.byKey(const ValueKey('client-update-pkg-btn')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'gói desktop thiếu trong manifest: khóa nút tải, vẫn còn lệnh cài',
    (tester) async {
      await _pump(
        tester,
        _FakeRepo(_status(linuxUiUrl: null)),
        platform: TargetPlatform.linux,
        serverAddress: 'http://192.168.1.50:8787',
      );
      final btn = tester.widget<FilledButton>(
        find.byKey(const ValueKey('client-update-pkg-btn')),
      );
      expect(btn.onPressed, isNull);
      expect(
        find.byKey(const ValueKey('client-update-no-pkg-note')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('client-update-copy-command-btn')),
        findsOneWidget,
      );
    },
  );

  test('isLoopbackServerAddress', () {
    expect(isLoopbackServerAddress('127.0.0.1:8787'), isTrue);
    expect(isLoopbackServerAddress('http://localhost:8787'), isTrue);
    expect(isLoopbackServerAddress('https://agents.muop.vn/proxy'), isFalse);
    expect(isLoopbackServerAddress('192.168.1.5'), isFalse);
    expect(isLoopbackServerAddress(''), isFalse);
  });

  test('khối client thiếu thì rơi về khối mobile của máy chủ cũ', () {
    final s = UpdateStatus.fromJson({
      'ok': true,
      'client': {'latestVersion': '1.3.0-1', 'linuxUiUrl': 'https://x/u.deb'},
    });
    expect(s.client.linuxUiUrl, 'https://x/u.deb');
  });

  testWidgets('màn nhỏ 320x568 không tràn', (tester) async {
    await _pump(tester, _FakeRepo(_status()), size: const Size(320, 568));
    expect(tester.takeException(), isNull);
  });
}
