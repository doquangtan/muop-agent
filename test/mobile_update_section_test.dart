import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/update/domain/update_entities.dart';
import 'package:muop_agent/features/update/domain/update_repository.dart';
import 'package:muop_agent/features/update/presentation/mobile_update_section.dart';

const _addr = 'http://127.0.0.1:8787';

UpdateStatus _status({
  String? mobileLatest = '1.2.0-30',
  String? apkUrl =
      'https://agents.muop.vn/assets/downloads/muop-agent-1.2.0-30.apk',
  String notes = 'Có gì mới',
  String currentVersion = '1.2.0-30',
}) => UpdateStatus(
  ok: true,
  currentVersion: currentVersion,
  state: UpdatePhase.idle,
  latestVersion: currentVersion,
  mobile: MobileRelease(
    latestVersion: mobileLatest,
    notes: notes,
    apkUrl: apkUrl,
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
              MobileUpdateSection(
                serverAddress: _addr,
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
  test('isMobileUpdateAvailable so phiên bản app với bản di động', () {
    const r = MobileRelease(latestVersion: '1.2.0-30');
    expect(isMobileUpdateAvailable('1.1.26-26', r), isTrue);
    expect(isMobileUpdateAvailable('1.2.0-30', r), isFalse);
    expect(isMobileUpdateAvailable('1.2.0-31', r), isFalse);
    expect(isMobileUpdateAvailable('1.2.0-29', r), isTrue);
    expect(isMobileUpdateAvailable(null, r), isFalse);
    expect(isMobileUpdateAvailable('1.1.0', const MobileRelease()), isFalse);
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
    expect(withMobile.mobile.latestVersion, '1.2.0-30');
    expect(withMobile.mobile.apkUrl, 'https://x/y.apk');
    expect(UpdateStatus.fromJson({'ok': true}).mobile.hasVersion, isFalse);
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
    expect(find.byKey(const ValueKey('mobile-update-apk-btn')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('mobile-update-play-btn')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('mobile-update-apk-btn')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('mobile-update-play-btn')));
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
      find.byKey(const ValueKey('mobile-update-apk-btn')),
    );
    expect(apk.onPressed, isNull);
    expect(
      find.byKey(const ValueKey('mobile-update-no-apk-note')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('mobile-update-play-btn')),
      findsOneWidget,
    );
  });

  testWidgets('đã mới nhất và chưa có thông tin đều có chữ tiếng Việt', (
    tester,
  ) async {
    await _pump(tester, _FakeRepo(_status()), appVersion: '1.2.0-30');
    expect(
      find.byKey(const ValueKey('mobile-update-uptodate')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('mobile-update-apk-btn')), findsNothing);

    await _pump(tester, _FakeRepo(_status(mobileLatest: null)));
    expect(find.byKey(const ValueKey('mobile-update-unknown')), findsOneWidget);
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
        find.byKey(const ValueKey('mobile-update-uptodate')),
        findsOneWidget,
      );
      repo.calls.clear();

      await tester.tap(find.byKey(const ValueKey('mobile-update-check-btn')));
      await tester.pump();
      expect(find.text('Đang kiểm tra…'), findsOneWidget);
      // Chưa có phản hồi: dữ liệu giữ nguyên, không cập nhật lạc quan
      expect(
        find.byKey(const ValueKey('mobile-update-available')),
        findsNothing,
      );

      repo.checkGate!.complete(_status());
      await tester.pump();
      await tester.pump();
      expect(
        find.byKey(const ValueKey('mobile-update-available')),
        findsOneWidget,
      );
      expect(find.text('Kiểm tra ngay'), findsOneWidget);
      expect(repo.calls, ['checkUpdate', 'fetchStatus']);
    },
  );

  testWidgets('Google Play không mở được: báo lỗi, không kẹt', (tester) async {
    await _pump(tester, _FakeRepo(_status()), urlLauncher: (_) async => false);
    await tester.tap(find.byKey(const ValueKey('mobile-update-play-btn')));
    await tester.pump();
    expect(find.text('Không mở được Google Play.'), findsOneWidget);
  });

  testWidgets(
    'iOS: chỉ báo có bản mới, không có nút APK/Play; desktop không hiện',
    (tester) async {
      await _pump(tester, _FakeRepo(_status()), platform: TargetPlatform.iOS);
      expect(find.text('Có bản mới 1.2.0-30'), findsOneWidget);
      expect(find.byKey(const ValueKey('mobile-update-apk-btn')), findsNothing);
      expect(
        find.byKey(const ValueKey('mobile-update-play-btn')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('mobile-update-ios-note')),
        findsOneWidget,
      );

      await _pump(tester, _FakeRepo(_status()), platform: TargetPlatform.linux);
      expect(find.byKey(const ValueKey('mobile-update-card')), findsNothing);
    },
  );

  testWidgets('màn nhỏ 320x568 không tràn', (tester) async {
    await _pump(tester, _FakeRepo(_status()), size: const Size(320, 568));
    expect(tester.takeException(), isNull);
  });
}
