import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_linear_progress.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/update/domain/update_entities.dart';
import 'package:muop_agent/features/update/domain/update_repository.dart';
import 'package:muop_agent/features/update/presentation/update_banner.dart';
import 'package:muop_agent/features/update/presentation/update_section.dart';

const _serverAddr = 'http://127.0.0.1:8787';

UpdateStatus _makeStatus({
  bool ok = true,
  String currentVersion = '1.1.22',
  UpdatePlatform platform = UpdatePlatform.linux,
  UpdateComponents components = const UpdateComponents(server: true, ui: true),
  UpdatePhase state = UpdatePhase.idle,
  String? latestVersion = '1.1.22',
  String notes = '',
  String? publishedAt,
  bool mandatory = false,
  String? checkedAt,
  UpdateProgress? progress,
  String? error,
  String? blockedReason,
  String? apkUrl,
  String? installCommand,
  UpdateConfig config = const UpdateConfig(
    url: 'https://agents.muop.vn/manifest.json',
    autoCheck: true,
  ),
}) {
  return UpdateStatus(
    ok: ok,
    currentVersion: currentVersion,
    platform: platform,
    components: components,
    state: state,
    latestVersion: latestVersion,
    notes: notes,
    publishedAt: publishedAt,
    mandatory: mandatory,
    checkedAt: checkedAt,
    progress: progress,
    error: error,
    blockedReason: blockedReason,
    apkUrl: apkUrl,
    installCommand: installCommand,
    config: config,
  );
}

class _ApplyCall {
  _ApplyCall({this.password, required this.savePassword, required this.force});
  final String? password;
  final bool savePassword;
  final bool force;
}

class _FakeUpdateRepository implements UpdateRepository {
  _FakeUpdateRepository({
    UpdateStatus? initialStatus,
    bool initialConnected = true,
  }) : _current = initialStatus,
       _connected = initialConnected;

  UpdateStatus? _current;
  bool _connected;

  final List<String> calls = [];
  final List<_ApplyCall> applyCalls = [];
  final List<UpdateConfig> savedConfigs = [];

  final _statusController = StreamController<UpdateStatus>.broadcast(
    sync: true,
  );
  final _socketController = StreamController<bool>.broadcast(sync: true);

  Future<UpdateStatus> Function()? onFetchStatus;
  Future<UpdateStatus> Function()? onCheckUpdate;
  Future<UpdateStatus> Function()? onDownloadUpdate;
  Future<UpdateStatus> Function()? onCancelUpdate;
  Future<UpdateApplyResult> Function(_ApplyCall call)? onApplyUpdate;
  Future<UpdateConfigResult> Function(UpdateConfig config)? onSaveConfig;

  void setStatus(UpdateStatus next, {bool broadcast = true}) {
    _current = next;
    if (broadcast && !_statusController.isClosed) {
      _statusController.add(next);
    }
  }

  void setConnected(bool connected) {
    _connected = connected;
    if (!_socketController.isClosed) {
      _socketController.add(connected);
    }
  }

  void dispose() {
    _statusController.close();
    _socketController.close();
  }

  @override
  UpdateStatus? statusFor(String serverAddress) => _current;

  @override
  Stream<UpdateStatus> get statusStream => _statusController.stream;

  @override
  bool get isSocketConnected => _connected;

  @override
  Stream<bool> get socketConnectedStream => _socketController.stream;

  @override
  Future<UpdateStatus> fetchStatus(String serverAddress) async {
    calls.add('fetchStatus');
    final result = onFetchStatus != null
        ? await onFetchStatus!()
        : await Future<UpdateStatus>.microtask(() => _current ?? _makeStatus());
    if (result.ok) {
      _current = result;
      if (!_statusController.isClosed) _statusController.add(result);
    }
    return result;
  }

  @override
  Future<UpdateStatus> checkUpdate(String serverAddress) async {
    calls.add('checkUpdate');
    final result = onCheckUpdate != null
        ? await onCheckUpdate!()
        : (_current ?? _makeStatus());
    if (result.ok) {
      _current = result;
      if (!_statusController.isClosed) _statusController.add(result);
    }
    return result;
  }

  @override
  Future<UpdateStatus> downloadUpdate(String serverAddress) async {
    calls.add('downloadUpdate');
    final result = onDownloadUpdate != null
        ? await onDownloadUpdate!()
        : _makeStatus(
            state: UpdatePhase.downloading,
            latestVersion: '1.2.0',
            progress: const UpdateProgress(
              downloadedBytes: 400,
              totalBytes: 1000,
            ),
          );
    if (result.ok) {
      _current = result;
      if (!_statusController.isClosed) _statusController.add(result);
    }
    return result;
  }

  @override
  Future<UpdateStatus> cancelUpdate(String serverAddress) async {
    calls.add('cancelUpdate');
    final result = onCancelUpdate != null
        ? await onCancelUpdate!()
        : _makeStatus(state: UpdatePhase.available, latestVersion: '1.2.0');
    if (result.ok) {
      _current = result;
      if (!_statusController.isClosed) _statusController.add(result);
    }
    return result;
  }

  @override
  Future<UpdateApplyResult> applyUpdate(
    String serverAddress, {
    String? password,
    bool savePassword = false,
    bool force = false,
  }) async {
    calls.add('applyUpdate');
    final call = _ApplyCall(
      password: password,
      savePassword: savePassword,
      force: force,
    );
    applyCalls.add(call);
    final res = onApplyUpdate != null
        ? await onApplyUpdate!(call)
        : UpdateApplyResult(
            ok: true,
            status: _makeStatus(
              state: UpdatePhase.installing,
              latestVersion: '1.2.0',
            ),
          );
    if (res.status != null) {
      _current = res.status;
      if (!_statusController.isClosed) _statusController.add(res.status!);
    }
    return res;
  }

  @override
  Future<UpdateConfigResult> fetchConfig(String serverAddress) async {
    calls.add('fetchConfig');
    return UpdateConfigResult(
      ok: true,
      config: _current?.config ?? const UpdateConfig(),
    );
  }

  @override
  Future<UpdateConfigResult> saveConfig(
    String serverAddress,
    UpdateConfig config,
  ) async {
    calls.add('saveConfig');
    savedConfigs.add(config);
    final res = onSaveConfig != null
        ? await onSaveConfig!(config)
        : UpdateConfigResult(ok: true, config: config);
    if (res.ok && _current != null) {
      _current = _current!.copyWith(config: res.config);
      if (!_statusController.isClosed) _statusController.add(_current!);
    }
    return res;
  }
}

Future<void> _pumpSection(
  WidgetTester tester,
  _FakeUpdateRepository repo, {
  Future<String?> Function()? appVersionLoader,
  TargetPlatform? platformOverride,
  bool? isWebOverride,
  Size surfaceSize = const Size(600, 900),
  bool disableAnimations = false,
}) async {
  tester.view.physicalSize = surfaceSize;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  await tester.pumpWidget(
    MediaQuery(
      data: MediaQueryData(
        size: surfaceSize,
        disableAnimations: disableAnimations,
      ),
      child: MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF252932),
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: ListView(
            padding: const EdgeInsets.all(12),
            children: [
              UpdateSection(
                serverAddress: _serverAddr,
                repository: repo,
                appVersionLoader: appVersionLoader ?? () async => '1.1.22',
                platformOverride: platformOverride ?? TargetPlatform.linux,
                isWebOverride: isWebOverride ?? false,
              ),
            ],
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 250));
}

void main() {
  testWidgets(
    'hiển thị đầy đủ mọi trạng thái và không dùng CircularProgressIndicator',
    (tester) async {
      final repo = _FakeUpdateRepository(
        initialStatus: _makeStatus(
          state: UpdatePhase.idle,
          currentVersion: '1.1.22',
          latestVersion: '1.1.22',
        ),
      );
      addTearDown(repo.dispose);

      await _pumpSection(tester, repo, disableAnimations: true);
      expect(find.text('Phiên bản hiện tại: 1.1.22'), findsOneWidget);
      expect(find.text('Đã là bản mới nhất'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      // checking
      repo.setStatus(_makeStatus(state: UpdatePhase.checking));
      await tester.pump();
      expect(find.text('Đang kiểm tra cập nhật…'), findsOneWidget);
      expect(find.byType(ThrottledLinearProgress), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      // available
      repo.setStatus(
        _makeStatus(
          state: UpdatePhase.available,
          latestVersion: '1.2.0',
          notes: 'Cập nhật bảo mật mới',
          publishedAt: '2026-12-25T10:00:00Z',
          mandatory: true,
        ),
      );
      await tester.pump();
      expect(find.text('Có bản 1.2.0'), findsOneWidget);
      expect(find.text('Bắt buộc'), findsOneWidget);
      expect(find.text('25/12/2026'), findsOneWidget);
      expect(find.text('Cập nhật bảo mật mới'), findsOneWidget);
      expect(find.text('Tải về'), findsOneWidget);

      // downloading có phần trăm
      repo.setStatus(
        _makeStatus(
          state: UpdatePhase.downloading,
          latestVersion: '1.2.0',
          progress: const UpdateProgress(
            downloadedBytes: 400000,
            totalBytes: 1000000,
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Đang tải 40%'), findsOneWidget);
      expect(find.text('Hủy'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      // downloading chưa rõ tổng dung lượng -> dùng ThrottledLinearProgress
      repo.setStatus(
        _makeStatus(
          state: UpdatePhase.downloading,
          latestVersion: '1.2.0',
          progress: const UpdateProgress(downloadedBytes: 1200, totalBytes: 0),
        ),
      );
      await tester.pump();
      expect(find.text('Đang tải…'), findsOneWidget);
      expect(find.byType(ThrottledLinearProgress), findsOneWidget);

      // ready
      repo.setStatus(
        _makeStatus(state: UpdatePhase.ready, latestVersion: '1.2.0'),
      );
      await tester.pump();
      expect(find.text('Đã tải, sẵn sàng cài (1.2.0)'), findsOneWidget);
      expect(find.text('Cài đặt'), findsOneWidget);

      // installing
      repo.setStatus(
        _makeStatus(state: UpdatePhase.installing, latestVersion: '1.2.0'),
      );
      await tester.pump();
      expect(find.text('Đang cài…'), findsOneWidget);
      expect(find.byType(ThrottledLinearProgress), findsOneWidget);

      // restarting
      repo.setStatus(
        _makeStatus(state: UpdatePhase.restarting, latestVersion: '1.2.0'),
      );
      await tester.pump();
      expect(find.text('Đang khởi động lại, tự kết nối lại…'), findsOneWidget);
      expect(find.byType(ThrottledLinearProgress), findsOneWidget);

      // failed
      repo.setStatus(
        _makeStatus(state: UpdatePhase.failed, error: 'Sai chữ ký gói'),
      );
      await tester.pump();
      expect(find.text('Cập nhật thất bại: Sai chữ ký gói'), findsOneWidget);
      expect(find.text('Thử lại'), findsOneWidget);
    },
  );

  testWidgets(
    'bấm Kiểm tra / Tải về hiện bận NGAY trước khi server trả lời, không đổi dữ liệu lạc quan và gọi fetchStatus đối soát',
    (tester) async {
      final repo = _FakeUpdateRepository(
        initialStatus: _makeStatus(
          state: UpdatePhase.idle,
          currentVersion: '1.1.22',
          latestVersion: '1.1.22',
        ),
      );
      addTearDown(repo.dispose);

      final checkCompleter = Completer<UpdateStatus>();
      repo.onCheckUpdate = () => checkCompleter.future;

      await _pumpSection(tester, repo, disableAnimations: true);
      repo.calls.clear();

      // Bấm Kiểm tra ngay -> bận ngay trong 1 khung hình, dữ liệu vẫn idle
      await tester.tap(find.byKey(const ValueKey('update-check-btn')));
      await tester.pump();

      expect(find.text('Đang kiểm tra…'), findsOneWidget);
      expect(find.text('Đã là bản mới nhất'), findsOneWidget);
      expect(find.byType(ThrottledSpinner), findsOneWidget);
      final checkBtn = tester.widget<OutlinedButton>(
        find.byKey(const ValueKey('update-check-btn')),
      );
      expect(checkBtn.onPressed, isNull);

      // Server trả về available
      checkCompleter.complete(
        _makeStatus(state: UpdatePhase.available, latestVersion: '1.2.0'),
      );
      await tester.pump();
      await tester.pump();

      expect(find.text('Có bản 1.2.0'), findsOneWidget);
      expect(repo.calls, ['checkUpdate', 'fetchStatus']);

      // Bấm Tải về -> bận ngay, chưa đổi sang downloading trước khi server trả lời
      repo.calls.clear();
      final downloadCompleter = Completer<UpdateStatus>();
      repo.onDownloadUpdate = () => downloadCompleter.future;

      await tester.tap(find.byKey(const ValueKey('update-download-btn')));
      await tester.pump();

      expect(find.text('Đang tải…'), findsOneWidget);
      expect(find.text('Có bản 1.2.0'), findsOneWidget);
      final dlBtn = tester.widget<FilledButton>(
        find.byKey(const ValueKey('update-download-btn')),
      );
      expect(dlBtn.onPressed, isNull);

      downloadCompleter.complete(
        _makeStatus(
          state: UpdatePhase.downloading,
          latestVersion: '1.2.0',
          progress: const UpdateProgress(
            downloadedBytes: 250,
            totalBytes: 1000,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.text('Đang tải 25%'), findsOneWidget);
      expect(repo.calls, ['downloadUpdate', 'fetchStatus']);
    },
  );

  testWidgets(
    'apply lỗi không kẹt trạng thái bận và vẫn đối soát fetchStatus',
    (tester) async {
      final repo = _FakeUpdateRepository(
        initialStatus: _makeStatus(
          state: UpdatePhase.ready,
          latestVersion: '1.2.0',
        ),
      );
      addTearDown(repo.dispose);

      final applyCompleter = Completer<UpdateApplyResult>();
      repo.onApplyUpdate = (_) => applyCompleter.future;

      await _pumpSection(tester, repo, disableAnimations: true);
      repo.calls.clear();

      await tester.tap(find.byKey(const ValueKey('update-install-btn')));
      await tester.pump();
      expect(find.text('Đang cài…'), findsOneWidget);

      applyCompleter.complete(
        UpdateApplyResult.failure('Không đủ dung lượng ổ đĩa'),
      );
      await tester.pump();
      await tester.pump();

      expect(find.text('Không đủ dung lượng ổ đĩa'), findsOneWidget);
      expect(find.text('Cài đặt'), findsOneWidget);
      final installBtn = tester.widget<FilledButton>(
        find.byKey(const ValueKey('update-install-btn')),
      );
      expect(installBtn.onPressed, isNotNull);
      expect(repo.calls, ['applyUpdate', 'fetchStatus']);
    },
  );

  testWidgets(
    'needsPassword mở hộp thoại mật khẩu sudo rồi gọi lại apply với mật khẩu',
    (tester) async {
      final repo = _FakeUpdateRepository(
        initialStatus: _makeStatus(
          state: UpdatePhase.ready,
          latestVersion: '1.2.0',
        ),
      );
      addTearDown(repo.dispose);

      var attempt = 0;
      repo.onApplyUpdate = (call) async {
        attempt++;
        if (attempt == 1) {
          return const UpdateApplyResult(
            ok: false,
            needsPassword: true,
            passwordKind: 'sudo',
            error: 'Cần mật khẩu sudo để cài gói hệ thống',
          );
        }
        return UpdateApplyResult(
          ok: true,
          status: _makeStatus(
            state: UpdatePhase.installing,
            latestVersion: '1.2.0',
          ),
        );
      };

      await _pumpSection(tester, repo, disableAnimations: true);
      repo.calls.clear();

      await tester.tap(find.byKey(const ValueKey('update-install-btn')));
      await tester.pump();
      await tester.pump();

      // Hộp thoại mật khẩu sudo hiện lên
      expect(find.text('Nhập mật khẩu sudo'), findsOneWidget);
      expect(
        find.text('Cần mật khẩu sudo để cài gói hệ thống'),
        findsOneWidget,
      );

      await tester.enterText(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(TextField),
        ),
        'secret-pass',
      );
      await tester.tap(find.byType(CheckboxListTile));
      await tester.pump();

      await tester.tap(find.text('Xác nhận'));
      await tester.pump();
      await tester.pump();

      expect(repo.applyCalls.length, 2);
      expect(repo.applyCalls[0].password, isNull);
      expect(repo.applyCalls[1].password, 'secret-pass');
      expect(repo.applyCalls[1].savePassword, isTrue);
      expect(find.text('Đang cài…'), findsOneWidget);
      expect(repo.calls, ['applyUpdate', 'applyUpdate', 'fetchStatus']);
    },
  );

  testWidgets(
    'blockedReason khóa nút Cài đặt và cho phép Cài dù đang chạy (force)',
    (tester) async {
      final repo = _FakeUpdateRepository(
        initialStatus: _makeStatus(
          state: UpdatePhase.ready,
          latestVersion: '1.2.0',
          blockedReason: 'Đang có 2 lượt chat đang chạy',
        ),
      );
      addTearDown(repo.dispose);

      await _pumpSection(tester, repo, disableAnimations: true);
      repo.calls.clear();

      expect(find.text('Đang có 2 lượt chat đang chạy'), findsOneWidget);
      final installBtn = tester.widget<FilledButton>(
        find.byKey(const ValueKey('update-install-btn')),
      );
      expect(installBtn.onPressed, isNull);
      expect(find.text('Cài dù đang chạy'), findsOneWidget);

      // Bấm Cài dù đang chạy -> hộp thoại xác nhận -> xác nhận -> gọi apply với force=true
      await tester.tap(find.byKey(const ValueKey('update-force-install-btn')));
      await tester.pump();
      expect(find.text('Cài dù đang chạy?'), findsOneWidget);

      await tester.tap(find.text('Cài ngay'));
      await tester.pump();
      await tester.pump();

      expect(repo.applyCalls.length, 1);
      expect(repo.applyCalls.first.force, isTrue);
      expect(repo.calls, ['applyUpdate', 'fetchStatus']);
      expect(find.text('Đang cài…'), findsOneWidget);
    },
  );

  testWidgets(
    'mất socket lúc installing/restarting không báo lỗi mất kết nối, kết nối lại tự GET và hiện Đã cập nhật lên X',
    (tester) async {
      final repo = _FakeUpdateRepository(
        initialStatus: _makeStatus(
          state: UpdatePhase.installing,
          currentVersion: '1.1.22',
          latestVersion: '1.2.0',
        ),
        initialConnected: true,
      );
      addTearDown(repo.dispose);

      await _pumpSection(tester, repo, disableAnimations: true);
      expect(find.text('Đang cài…'), findsOneWidget);
      repo.calls.clear();

      // Socket đứt lúc đang cài -> coi là đang khởi động lại, không báo lỗi kết nối
      repo.setConnected(false);
      await tester.pump();
      expect(find.text('Đang khởi động lại, tự kết nối lại…'), findsOneWidget);
      expect(find.textContaining('Mất kết nối'), findsNothing);

      // Server khởi động xong bản mới 1.2.0 -> socket kết nối lại -> tự GET status
      repo.onFetchStatus = () async => _makeStatus(
        state: UpdatePhase.idle,
        currentVersion: '1.2.0',
        latestVersion: '1.2.0',
      );
      repo.setConnected(true);
      await tester.pump();
      await tester.pump();

      expect(repo.calls, contains('fetchStatus'));
      expect(find.text('Đã cập nhật lên 1.2.0'), findsOneWidget);
      expect(find.text('Phiên bản hiện tại: 1.2.0'), findsOneWidget);
    },
  );

  testWidgets(
    'URL cập nhật cố định, không có ô nhập; chỉ lưu autoCheck khi bấm Lưu và đối soát fetchStatus',
    (tester) async {
      final repo = _FakeUpdateRepository(
        initialStatus: _makeStatus(
          config: const UpdateConfig(
            url: 'https://agents.muop.vn',
            autoCheck: false,
          ),
        ),
      );
      addTearDown(repo.dispose);

      final saveCompleter = Completer<UpdateConfigResult>();
      repo.onSaveConfig = (_) => saveCompleter.future;

      await _pumpSection(tester, repo, disableAnimations: true);
      repo.calls.clear();

      // Không còn ô nhập URL; hiện địa chỉ cố định dạng chỉ đọc
      expect(find.byKey(const ValueKey('update-url-field')), findsNothing);
      expect(
        find.byKey(const ValueKey('update-fixed-url-text')),
        findsOneWidget,
      );
      expect(find.text('https://agents.muop.vn'), findsOneWidget);

      // Đổi công tắc -> chưa gọi saveConfig ngay
      await tester.tap(find.byKey(const ValueKey('update-autocheck-switch')));
      await tester.pump();
      expect(repo.savedConfigs, isEmpty);

      // Bấm Lưu -> hiện Đang lưu… ngay
      await tester.tap(find.byKey(const ValueKey('update-save-config-btn')));
      await tester.pump();
      expect(find.text('Đang lưu…'), findsOneWidget);

      saveCompleter.complete(
        const UpdateConfigResult(
          ok: true,
          config: UpdateConfig(url: 'https://agents.muop.vn', autoCheck: true),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(repo.savedConfigs.length, 1);
      // Chỉ autoCheck thay đổi; URL gửi đi là URL cố định hiện tại
      expect(repo.savedConfigs.first.url, 'https://agents.muop.vn');
      expect(repo.savedConfigs.first.autoCheck, isTrue);
      expect(repo.calls, ['saveConfig', 'fetchStatus']);
      expect(find.text('Lưu'), findsOneWidget);
    },
  );

  testWidgets(
    'client cũ hơn server hiện ghi chú, lệnh cài (desktop) và không còn nút APK (Android)',
    (tester) async {
      final repo = _FakeUpdateRepository(
        initialStatus: _makeStatus(
          currentVersion: '1.2.0',
          latestVersion: '1.2.0',
          installCommand: 'curl -fsSL https://agents.muop.vn/install.sh | sh',
          apkUrl: 'https://agents.muop.vn/muop-agent-1.2.0.apk',
        ),
      );
      addTearDown(repo.dispose);

      // Desktop Linux: hiện installCommand + nút Chạy qua SSH, không hiện nút APK
      await _pumpSection(
        tester,
        repo,
        appVersionLoader: () async => '1.1.20',
        platformOverride: TargetPlatform.linux,
        disableAnimations: true,
      );
      expect(
        find.text('Ứng dụng này là 1.1.20, máy chủ là 1.2.0'),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('update-install-command')),
        findsOneWidget,
      );
      expect(find.text('Sao chép'), findsNothing);
      expect(find.text('Chạy qua SSH'), findsOneWidget);
      final run = find.byKey(const ValueKey('update-run-command-btn'));
      await tester.ensureVisible(run);
      await tester.tap(run);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('install-command-confirm')), findsOneWidget);
      await tester.tap(find.text('Hủy').last);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('update-open-apk-btn')), findsNothing);

      // Android: nút APK đã chuyển sang nhóm "Cập nhật ứng dụng" (MobileUpdateSection)
      await _pumpSection(
        tester,
        repo,
        appVersionLoader: () async => '1.1.20',
        platformOverride: TargetPlatform.android,
        disableAnimations: true,
      );
      expect(
        find.text('Ứng dụng này là 1.1.20, máy chủ là 1.2.0'),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('update-open-apk-btn')), findsNothing);
      expect(
        find.byKey(const ValueKey('update-install-command')),
        findsNothing,
      );
    },
  );

  testWidgets(
    'UpdateBanner và UpdateSection dùng chung một nguồn UpdateRepository',
    (tester) async {
      final repo = _FakeUpdateRepository(
        initialStatus: _makeStatus(
          state: UpdatePhase.idle,
          currentVersion: '1.1.22',
          latestVersion: '1.1.22',
        ),
      );
      addTearDown(repo.dispose);

      var bannerTapped = false;
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(600, 900),
            disableAnimations: true,
          ),
          child: MaterialApp(
            theme: buildAppTheme(
              seedColor: const Color(0xFF252932),
              brightness: Brightness.dark,
            ),
            home: Scaffold(
              body: ListView(
                children: [
                  UpdateBanner(
                    serverAddress: _serverAddr,
                    repository: repo,
                    onTap: () => bannerTapped = true,
                  ),
                  UpdateSection(
                    serverAddress: _serverAddr,
                    repository: repo,
                    appVersionLoader: () async => '1.1.22',
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      // Khi idle: banner ẩn
      expect(find.byKey(const ValueKey('sidebar-update-banner')), findsNothing);

      // Server đẩy update:status available -> cả banner và section đều hiện bản 1.3.0
      repo.setStatus(
        _makeStatus(state: UpdatePhase.available, latestVersion: '1.3.0'),
      );
      await tester.pump();

      expect(
        find.byKey(const ValueKey('sidebar-update-banner')),
        findsOneWidget,
      );
      expect(find.text('Có bản mới 1.3.0'), findsOneWidget);
      expect(find.text('Có bản 1.3.0'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('sidebar-update-banner')));
      await tester.pump();
      expect(bannerTapped, isTrue);

      // Về idle -> banner thu gọn
      repo.setStatus(
        _makeStatus(
          state: UpdatePhase.idle,
          currentVersion: '1.3.0',
          latestVersion: '1.3.0',
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('sidebar-update-banner')), findsNothing);
    },
  );

  for (final size in const [Size(360, 640), Size(320, 568)]) {
    testWidgets(
      'không tràn giao diện ở viewport ${size.width.toInt()}x${size.height.toInt()}',
      (tester) async {
        final repo = _FakeUpdateRepository(
          initialStatus: _makeStatus(
            state: UpdatePhase.ready,
            currentVersion: '1.2.0',
            latestVersion: '1.3.0',
            notes: 'Ghi chú phát hành rất dài để kiểm tra khả năng xuống dòng trên màn hình nhỏ mà không gây lỗi RenderFlex overflow.',
            publishedAt: '2026-12-25T10:00:00Z',
            blockedReason: 'Đang có nhiều lượt xử lý AI chạy đồng thời trên máy chủ cần hoàn tất trước khi cài đặt.',
            installCommand: 'curl -fsSL https://agents.muop.vn/releases/install-muop-agent-linux-x86_64.sh | sh',
          ),
        );
        addTearDown(repo.dispose);

        await _pumpSection(
          tester,
          repo,
          appVersionLoader: () async => '1.1.20',
          platformOverride: TargetPlatform.linux,
          surfaceSize: size,
          disableAnimations: false,
        );

        expect(tester.takeException(), isNull);
        expect(
          find.byKey(const ValueKey('update-section-card')),
          findsOneWidget,
        );
        expect(find.text('Cài dù đang chạy'), findsOneWidget);
        expect(
          find.text('Ứng dụng này là 1.1.20, máy chủ là 1.2.0'),
          findsOneWidget,
        );
      },
    );
  }
}
