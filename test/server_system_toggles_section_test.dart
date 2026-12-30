import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/settings/data/system_toggles_repository.dart';
import 'package:muop_agent/features/settings/domain/system_toggles_entities.dart';
import 'package:muop_agent/features/settings/presentation/server_system_toggles_section.dart';
import 'package:muop_agent/features/ssh/domain/ssh_entities.dart';

class _SetToggleCall {
  const _SetToggleCall({
    required this.serverAddress,
    required this.id,
    required this.enabled,
    this.password,
    required this.savePassword,
  });

  final String serverAddress;
  final String id;
  final bool enabled;
  final String? password;
  final bool savePassword;
}

class _FakeSystemTogglesRepo implements SystemTogglesRepository {
  _FakeSystemTogglesRepo({required this.status});

  SystemTogglesStatus status;
  int fetchCount = 0;
  final calls = <_SetToggleCall>[];

  Completer<SystemTogglesStatus>? fetchGate;
  Future<SystemToggleActionResult> Function(_SetToggleCall call)? onSetToggle;

  @override
  Future<SystemTogglesStatus> fetchStatus(String serverAddress) async {
    fetchCount++;
    if (fetchGate != null) return fetchGate!.future;
    return status;
  }

  @override
  Future<SystemToggleActionResult> setToggle(
    String serverAddress, {
    required String id,
    required bool enabled,
    String? password,
    bool savePassword = false,
  }) async {
    final call = _SetToggleCall(
      serverAddress: serverAddress,
      id: id,
      enabled: enabled,
      password: password,
      savePassword: savePassword,
    );
    calls.add(call);
    if (onSetToggle != null) {
      return onSetToggle!(call);
    }
    return SystemToggleActionResult(
      ok: true,
      needsPassword: false,
      status: status,
    );
  }
}

SystemTogglesStatus _sampleStatus({
  bool screenStream = true,
  bool uinput = false,
  bool wol = false,
  bool hasSavedSudoPassword = false,
  bool uinputOutdated = false,
}) {
  return SystemTogglesStatus(
    ok: true,
    platform: 'linux',
    hasSavedSudoPassword: hasSavedSudoPassword,
    needsSudoPassword: !hasSavedSudoPassword,
    items: [
      SystemToggleItem(
        id: 'screen_stream',
        label: 'Chia sẻ màn hình',
        description: 'Cho phép xem và điều khiển màn hình máy chủ từ xa.',
        enabled: screenStream,
        supported: true,
        requiresSudo: false,
        state: screenStream ? 'enabled' : 'disabled',
        detail: screenStream
            ? 'Đang bật chia sẻ màn hình.'
            : 'Đang tắt chia sẻ màn hình.',
      ),
      SystemToggleItem(
        id: 'uinput',
        label: 'Mở khóa uinput',
        description: 'Cho phép gửi thao tác chuột và bàn phím.',
        enabled: uinput,
        supported: true,
        requiresSudo: true,
        state: uinputOutdated
            ? 'outdated'
            : (uinput ? 'enabled' : 'disabled'),
        detail: uinputOutdated
            ? 'Cần cập nhật helper uinput.'
            : (uinput ? 'uinput sẵn sàng.' : 'Chưa bật uinput.'),
      ),
      SystemToggleItem(
        id: 'wol',
        label: 'Wake-on-LAN',
        description: 'Cho phép đánh thức máy chủ qua mạng LAN.',
        enabled: wol,
        supported: true,
        requiresSudo: true,
        state: wol ? 'enabled' : 'disabled',
        detail: wol ? 'Đã bật Wake-on-LAN.' : 'Chưa bật Wake-on-LAN.',
      ),
    ],
  );
}

Future<void> _pumpSection(
  WidgetTester tester, {
  required _FakeSystemTogglesRepo repo,
  bool isConnected = true,
  bool disableAnimations = false,
  VoidCallback? onWakeInfoChanged,
  SystemTogglePasswordPrompt? passwordPrompt,
}) async {
  await tester.pumpWidget(
    MediaQuery(
      data: MediaQueryData(disableAnimations: disableAnimations),
      child: MaterialApp(
        theme: buildAppTheme(
          seedColor: kDefaultThemeSeed,
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: SingleChildScrollView(
            child: ServerSystemTogglesSection(
              serverAddress: 'localhost:8787',
              isConnected: isConnected,
              repository: repo,
              onWakeInfoChanged: onWakeInfoChanged,
              passwordPrompt: passwordPrompt,
            ),
          ),
        ),
      ),
    ),
  );
}

Switch _switchOf(WidgetTester tester, String id) =>
    tester.widget<Switch>(find.byKey(ValueKey('system-toggle-switch-$id')));

void main() {
  testWidgets('hiển thị chờ kết nối khi chưa kết nối máy chủ', (tester) async {
    final repo = _FakeSystemTogglesRepo(status: _sampleStatus());
    await _pumpSection(tester, repo: repo, isConnected: false);
    await tester.pump();

    expect(
      find.text('Chờ kết nối máy chủ để tải cài đặt hệ thống.'),
      findsOneWidget,
    );
    expect(repo.fetchCount, 0);
  });

  testWidgets('hiển thị đang tải rồi render đủ 3 Switch đúng trạng thái', (
    tester,
  ) async {
    final gate = Completer<SystemTogglesStatus>();
    final repo = _FakeSystemTogglesRepo(
      status: _sampleStatus(screenStream: true, uinput: false, wol: true),
    )..fetchGate = gate;

    await _pumpSection(tester, repo: repo);
    await tester.pump();

    expect(find.byKey(const ValueKey('system-toggles-loading')), findsOneWidget);
    expect(find.byType(ThrottledSpinner), findsOneWidget);
    expect(find.text('Đang tải cài đặt hệ thống…'), findsOneWidget);

    repo.fetchGate = null;
    gate.complete(
      _sampleStatus(
        screenStream: true,
        uinput: false,
        wol: true,
        uinputOutdated: true,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 220));

    expect(find.text('Chia sẻ màn hình'), findsOneWidget);
    expect(find.text('Mở khóa uinput'), findsOneWidget);
    expect(find.text('Wake-on-LAN'), findsOneWidget);
    expect(find.text('Bản cũ'), findsOneWidget);
    expect(find.text('Cần sudo'), findsNWidgets(2));

    expect(_switchOf(tester, 'screen_stream').value, isTrue);
    expect(_switchOf(tester, 'uinput').value, isFalse);
    expect(_switchOf(tester, 'wol').value, isTrue);
  });

  testWidgets(
    'bấm Switch không cần sudo: hiện bận ngay, khóa switch khác, không đổi lạc quan, đối soát GET',
    (tester) async {
      final repo = _FakeSystemTogglesRepo(
        status: _sampleStatus(screenStream: true, uinput: false, wol: false),
      );
      final postGate = Completer<SystemToggleActionResult>();
      repo.onSetToggle = (_) => postGate.future;

      await _pumpSection(tester, repo: repo);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));
      final loadsBefore = repo.fetchCount;

      await tester.tap(
        find.byKey(const ValueKey('system-toggle-switch-screen_stream')),
      );
      await tester.pump();

      // Phản hồi bận ngay trong 1 frame, khóa các switch khác và nút refresh
      expect(find.text('Đang tắt…'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('system-toggle-busy-screen_stream')),
        findsOneWidget,
      );
      expect(_switchOf(tester, 'uinput').onChanged, isNull);
      expect(_switchOf(tester, 'wol').onChanged, isNull);
      final refreshBtn = tester.widget<TextButton>(
        find.byKey(const ValueKey('system-toggles-refresh')),
      );
      expect(refreshBtn.onPressed, isNull);

      // Chưa có server xác nhận -> không đổi giá trị lạc quan khi POST hoàn tất nhưng trước GET
      final updated = _sampleStatus(screenStream: false);
      repo.status = updated;
      postGate.complete(
        SystemToggleActionResult(
          ok: true,
          needsPassword: false,
          status: updated,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));

      expect(find.text('Đang tắt…'), findsNothing);
      expect(repo.fetchCount, greaterThan(loadsBefore));
      expect(_switchOf(tester, 'screen_stream').value, isFalse);
      expect(_switchOf(tester, 'uinput').onChanged, isNotNull);
    },
  );

  testWidgets(
    'bật wol khi đã lưu mật khẩu sudo: không hỏi dialog và gọi onWakeInfoChanged',
    (tester) async {
      final repo = _FakeSystemTogglesRepo(
        status: _sampleStatus(wol: false, hasSavedSudoPassword: true),
      );
      repo.onSetToggle = (call) async {
        final next = _sampleStatus(wol: call.enabled, hasSavedSudoPassword: true);
        repo.status = next;
        return SystemToggleActionResult(
          ok: true,
          needsPassword: false,
          status: next,
        );
      };

      var promptCalls = 0;
      var wakeChangedCalls = 0;

      await _pumpSection(
        tester,
        repo: repo,
        onWakeInfoChanged: () => wakeChangedCalls++,
        passwordPrompt: (
          context, {
          required hostName,
          required address,
          hint,
          kind = 'ssh',
        }) async {
          promptCalls++;
          return const SshPasswordInput(password: 'pw', save: true);
        },
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));

      expect(
        find.byKey(const ValueKey('system-toggles-saved-sudo-badge')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('system-toggle-switch-wol')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));

      expect(promptCalls, 0);
      expect(wakeChangedCalls, 1);
      expect(repo.calls.single.password, isNull);
      expect(_switchOf(tester, 'wol').value, isTrue);
    },
  );

  testWidgets(
    'cần sudo: sai mật khẩu hỏi lại kèm hint, nhập đúng kèm savePassword thành công',
    (tester) async {
      final repo = _FakeSystemTogglesRepo(
        status: _sampleStatus(uinput: false, hasSavedSudoPassword: false),
      );
      repo.onSetToggle = (call) async {
        if (call.password == null) {
          return SystemToggleActionResult(
            ok: false,
            needsPassword: true,
            passwordKind: 'sudo',
            error: 'Cần mật khẩu sudo để thay đổi cài đặt này.',
            status: repo.status,
          );
        }
        if (call.password == 'wrong') {
          return SystemToggleActionResult(
            ok: false,
            needsPassword: true,
            passwordKind: 'sudo',
            error: 'Sai mật khẩu sudo, vui lòng nhập lại.',
            status: repo.status,
          );
        }
        final next = _sampleStatus(uinput: true, hasSavedSudoPassword: true);
        repo.status = next;
        return SystemToggleActionResult(
          ok: true,
          needsPassword: false,
          status: next,
        );
      };

      final prompts = <({String? hint, String kind, String hostName})>[];
      var attempt = 0;

      await _pumpSection(
        tester,
        repo: repo,
        passwordPrompt: (
          context, {
          required hostName,
          required address,
          hint,
          kind = 'ssh',
        }) async {
          prompts.add((hint: hint, kind: kind, hostName: hostName));
          attempt++;
          if (attempt == 1) {
            return const SshPasswordInput(password: 'wrong', save: false);
          }
          return const SshPasswordInput(password: 'correct', save: true);
        },
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));
      final loadsBefore = repo.fetchCount;

      await tester.tap(
        find.byKey(const ValueKey('system-toggle-switch-uinput')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));

      expect(prompts.length, 2);
      expect(prompts[0].kind, 'sudo');
      expect(prompts[0].hostName, 'Mở khóa uinput');
      expect(prompts[0].hint, 'Cần mật khẩu sudo để thay đổi cài đặt này.');
      expect(prompts[1].kind, 'sudo');
      expect(prompts[1].hint, 'Sai mật khẩu sudo, vui lòng nhập lại.');

      expect(repo.calls.length, 3);
      expect(repo.calls[0].password, isNull);
      expect(repo.calls[1].password, 'wrong');
      expect(repo.calls[1].savePassword, isFalse);
      expect(repo.calls[2].password, 'correct');
      expect(repo.calls[2].savePassword, isTrue);

      expect(repo.fetchCount, greaterThan(loadsBefore));
      expect(_switchOf(tester, 'uinput').value, isTrue);
      expect(
        find.byKey(const ValueKey('system-toggles-saved-sudo-badge')),
        findsOneWidget,
      );
    },
  );

  testWidgets('người dùng hủy dialog sudo: không kẹt bận và vẫn đối soát GET', (
    tester,
  ) async {
    final repo = _FakeSystemTogglesRepo(status: _sampleStatus(uinput: false));
    repo.onSetToggle = (_) async => SystemToggleActionResult(
      ok: false,
      needsPassword: true,
      passwordKind: 'sudo',
      error: 'Cần mật khẩu sudo.',
      status: repo.status,
    );

    await _pumpSection(
      tester,
      repo: repo,
      passwordPrompt: (
        context, {
        required hostName,
        required address,
        hint,
        kind = 'ssh',
      }) async => null,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 220));
    final loadsBefore = repo.fetchCount;

    await tester.tap(find.byKey(const ValueKey('system-toggle-switch-uinput')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 220));

    expect(find.text('Đang bật…'), findsNothing);
    expect(_switchOf(tester, 'uinput').value, isFalse);
    expect(_switchOf(tester, 'uinput').onChanged, isNotNull);
    expect(repo.fetchCount, greaterThan(loadsBefore));
  });

  testWidgets('POST ném ngoại lệ: hiện lỗi tiếng Việt, tắt bận, đối soát GET', (
    tester,
  ) async {
    final repo = _FakeSystemTogglesRepo(
      status: _sampleStatus(screenStream: false),
    );
    repo.onSetToggle = (_) async {
      throw const SystemTogglesException('Mất kết nối máy chủ.');
    };

    await _pumpSection(tester, repo: repo);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 220));
    final loadsBefore = repo.fetchCount;

    await tester.tap(
      find.byKey(const ValueKey('system-toggle-switch-screen_stream')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 220));

    expect(find.byKey(const ValueKey('system-toggles-error')), findsOneWidget);
    expect(find.textContaining('Mất kết nối máy chủ.'), findsOneWidget);
    expect(find.text('Đang bật…'), findsNothing);
    expect(_switchOf(tester, 'screen_stream').value, isFalse);
    expect(_switchOf(tester, 'screen_stream').onChanged, isNotNull);
    expect(repo.fetchCount, greaterThan(loadsBefore));
  });

  testWidgets('hỗ trợ disableAnimations (reduceMotion) không lỗi', (
    tester,
  ) async {
    final repo = _FakeSystemTogglesRepo(
      status: _sampleStatus(screenStream: false),
    );
    final postGate = Completer<SystemToggleActionResult>();
    repo.onSetToggle = (_) => postGate.future;

    await _pumpSection(tester, repo: repo, disableAnimations: true);
    await tester.pump();

    expect(_switchOf(tester, 'screen_stream').value, isFalse);

    await tester.tap(
      find.byKey(const ValueKey('system-toggle-switch-screen_stream')),
    );
    await tester.pump();

    expect(find.text('Đang bật…'), findsOneWidget);

    final next = _sampleStatus(screenStream: true);
    repo.status = next;
    postGate.complete(
      SystemToggleActionResult(ok: true, needsPassword: false, status: next),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('Đang bật…'), findsNothing);
    expect(_switchOf(tester, 'screen_stream').value, isTrue);
  });
}
