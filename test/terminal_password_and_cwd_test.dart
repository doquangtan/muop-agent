import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/chat/presentation/run_command_dialog.dart';
import 'package:muop_agent/features/ssh/domain/ssh_entities.dart';
import 'package:muop_agent/features/ssh/domain/ssh_repository.dart';
import 'package:muop_agent/features/ssh/presentation/ssh_terminal_panel.dart';

class _FakeSshRepository implements SshRepository {
  final StreamController<SshTerminalData> dataController =
      StreamController<SshTerminalData>.broadcast();
  final StreamController<SshTerminalClosed> closedController =
      StreamController<SshTerminalClosed>.broadcast();
  final StreamController<SshPasswordRequest> passwordController =
      StreamController<SshPasswordRequest>.broadcast();

  String sessionIdToOpen = 'ssh-1-99';
  String? lastOpenCwd;
  int? lastOpenHostId;

  SshTerminalAttachResult? attachResult;

  final List<({String sessionId, List<int> bytes})> sentInputs = [];
  final List<({String sessionId, String password, bool save})> sentPasswords =
      [];
  final List<String> listSessionsAddresses = [];

  Completer<String?>? nextPasswordCompleter;
  String? nextPasswordError;
  List<SshTerminalSession> sessionsOnServer = const [];
  List<SshHost> hosts = const [
    SshHost(
      id: 1,
      name: 'Máy này',
      host: '127.0.0.1',
      port: 22,
      username: 'john',
      authType: 'local',
      hasPassword: false,
      hasKey: false,
      builtin: true,
    ),
  ];

  void dispose() {
    dataController.close();
    closedController.close();
    passwordController.close();
  }

  @override
  Stream<SshTerminalData> get sshDataStream => dataController.stream;

  @override
  Stream<SshTerminalClosed> get sshClosedStream => closedController.stream;

  @override
  Stream<SshPasswordRequest> get sshPasswordRequestStream =>
      passwordController.stream;

  @override
  Future<List<SshHost>> fetchSshHosts(String address) async => hosts;

  @override
  Future<SshTerminalOpenResult> openSshTerminal(
    int hostId, {
    int cols = 100,
    int rows = 30,
    String? cwd,
  }) async {
    lastOpenHostId = hostId;
    lastOpenCwd = cwd;
    return SshTerminalOpenResult(
      ok: true,
      sessionId: sessionIdToOpen,
      error: '',
    );
  }

  @override
  Future<SshTerminalAttachResult> attachSshTerminal(String sessionId) async {
    return attachResult ??
        SshTerminalAttachResult(
          ok: true,
          sessionId: sessionId,
          hostName: 'Máy này',
          buffer: const [],
          error: '',
        );
  }

  @override
  Future<List<SshTerminalSession>> listSshTerminalSessions(
    String address,
  ) async {
    listSessionsAddresses.add(address);
    return sessionsOnServer;
  }

  @override
  void sendSshInput(String sessionId, List<int> bytes) {
    sentInputs.add((sessionId: sessionId, bytes: bytes));
  }

  @override
  Future<String?> sendSshPassword(
    String sessionId, {
    required String password,
    required bool save,
  }) {
    sentPasswords.add((sessionId: sessionId, password: password, save: save));
    final completer = nextPasswordCompleter;
    if (completer != null) {
      nextPasswordCompleter = null;
      return completer.future;
    }
    return Future<String?>.value(nextPasswordError);
  }

  @override
  void resizeSshTerminal(String sessionId, int cols, int rows) {}

  @override
  void closeSshTerminal(String sessionId) {}

  @override
  Future<String?> saveSshHost(
    String address, {
    required int id,
    required String name,
    required String host,
    required int port,
    required String username,
    required String authType,
    required String password,
    required String privateKey,
  }) async => null;

  @override
  Future<bool> deleteSshHost(String address, int id) async => true;

  @override
  Future<SshExecResult> execSshCommand(
    String address, {
    required int hostId,
    required String command,
    int timeoutSecs = 30,
    String password = '',
    bool savePassword = false,
  }) async => const SshExecResult(
    ok: true,
    exitCode: 0,
    stdout: '',
    stderr: '',
    error: '',
  );
}

Widget _wrapPanel(Widget child, {bool disableAnimations = false}) {
  return MaterialApp(
    theme: buildAppTheme(
      seedColor: const Color(0xFF4C8DFF),
      brightness: Brightness.dark,
    ),
    home: MediaQuery(
      data: MediaQueryData(
        size: const Size(800, 640),
        disableAnimations: disableAnimations,
      ),
      child: Scaffold(body: child),
    ),
  );
}

void main() {
  testWidgets(
    'truyền workingDirectory gửi cwd khi openSshTerminal và hiện nhãn terminal-cwd-label',
    (tester) async {
      final repo = _FakeSshRepository();
      addTearDown(repo.dispose);

      await tester.pumpWidget(
        _wrapPanel(
          SshTerminalPanel(
            hostId: 1,
            hostName: 'Máy này',
            hostAddress: 'john@127.0.0.1:22',
            serverAddress: 'http://127.0.0.1:8787',
            workingDirectory: '/home/john/Documents/muop-agent',
            sshRepository: repo,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(repo.lastOpenHostId, 1);
      expect(repo.lastOpenCwd, '/home/john/Documents/muop-agent');
      final cwdLabel = find.byKey(const Key('terminal-cwd-label'));
      expect(cwdLabel, findsOneWidget);
      expect(
        tester.widget<Text>(cwdLabel).data,
        '/home/john/Documents/muop-agent',
      );
    },
  );

  testWidgets(
    'thanh mật khẩu sudo hiện tại chỗ (không AlertDialog), khóa nút trong 1 frame, đối soát GET rồi thu gọn',
    (tester) async {
      final repo = _FakeSshRepository();
      addTearDown(repo.dispose);

      await tester.pumpWidget(
        _wrapPanel(
          SshTerminalPanel(
            hostId: 1,
            hostName: 'Máy này',
            hostAddress: 'john@127.0.0.1:22',
            serverAddress: 'http://127.0.0.1:8787',
            workingDirectory: '/srv/app',
            sshRepository: repo,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('terminal-inline-password-bar')), findsNothing);

      // Server phát yêu cầu mật khẩu sudo
      repo.passwordController.add(
        const SshPasswordRequest(
          sessionId: 'ssh-1-99',
          hostName: 'Máy này',
          wrong: false,
          kind: 'sudo',
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(AlertDialog), findsNothing);
      expect(
        find.byKey(const Key('terminal-inline-password-bar')),
        findsOneWidget,
      );
      expect(find.text('Lệnh sudo đang chờ mật khẩu'), findsOneWidget);
      expect(
        find.text('Lưu mật khẩu cho máy này (dùng cho sudo)'),
        findsOneWidget,
      );

      // Ô rỗng -> nút Xác nhận bị khóa
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const Key('terminal-password-submit')),
            )
            .onPressed,
        isNull,
      );

      // Nhập mật khẩu và bật lưu
      await tester.enterText(
        find.byKey(const Key('terminal-password-input')),
        's3cr3t',
      );
      await tester.tap(find.byKey(const Key('terminal-password-save')));
      await tester.pump();

      final completer = Completer<String?>();
      repo.nextPasswordCompleter = completer;
      repo.sessionsOnServer = const [
        SshTerminalSession(
          sessionId: 'ssh-1-99',
          hostId: 1,
          hostName: 'Máy này',
          startedAt: '2026-12-24T00:00:00Z',
          cwd: '/srv/app',
          awaitingPassword: false,
        ),
      ];

      // Bấm Xác nhận -> ngay trong 1 frame phải hiện 'Đang gửi…' + spinner + khóa nút
      await tester.tap(find.byKey(const Key('terminal-password-submit')));
      await tester.pump();

      expect(find.text('Đang gửi…'), findsOneWidget);
      expect(find.byType(ThrottledSpinner), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const Key('terminal-password-submit')),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<TextButton>(
              find.byKey(const Key('terminal-password-cancel')),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<Checkbox>(find.byKey(const Key('terminal-password-save')))
            .onChanged,
        isNull,
      );
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('terminal-password-input')))
            .enabled,
        isFalse,
      );

      expect(repo.sentPasswords, hasLength(1));
      expect(repo.sentPasswords.single.password, 's3cr3t');
      expect(repo.sentPasswords.single.save, isTrue);

      // Server xác nhận + đối soát GET trả awaitingPassword=false -> thanh thu gọn
      completer.complete(null);
      await tester.pumpAndSettle();

      expect(repo.listSessionsAddresses, ['http://127.0.0.1:8787']);
      expect(find.byKey(const Key('terminal-inline-password-bar')), findsNothing);
    },
  );

  testWidgets(
    'khi sendSshPassword trả lỗi hoặc đối soát báo wrong=true: tắt Đang gửi…, hiện lỗi tiếng Việt, không bị kẹt',
    (tester) async {
      final repo = _FakeSshRepository();
      addTearDown(repo.dispose);

      await tester.pumpWidget(
        _wrapPanel(
          SshTerminalPanel(
            hostId: 1,
            hostName: 'Máy này',
            hostAddress: 'john@127.0.0.1:22',
            serverAddress: 'http://127.0.0.1:8787',
            sshRepository: repo,
          ),
        ),
      );
      await tester.pumpAndSettle();

      repo.passwordController.add(
        const SshPasswordRequest(
          sessionId: 'ssh-1-99',
          hostName: 'Máy này',
          wrong: false,
          kind: 'sudo',
        ),
      );
      await tester.pumpAndSettle();

      // Trường hợp 1: sendSshPassword trả lỗi và server vẫn đang chờ mật khẩu
      repo.nextPasswordError = 'Quá thời gian gửi mật khẩu';
      repo.sessionsOnServer = const [
        SshTerminalSession(
          sessionId: 'ssh-1-99',
          hostId: 1,
          hostName: 'Máy này',
          startedAt: '2026-12-24T00:00:00Z',
          awaitingPassword: true,
          passwordKind: 'sudo',
        ),
      ];

      await tester.enterText(
        find.byKey(const Key('terminal-password-input')),
        'wrong1',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('terminal-password-submit')));
      await tester.pumpAndSettle();

      expect(find.text('Đang gửi…'), findsNothing);
      expect(find.text('Xác nhận'), findsOneWidget);
      expect(find.text('Quá thời gian gửi mật khẩu'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const Key('terminal-password-submit')),
            )
            .onPressed,
        isNotNull,
      );

      // Trường hợp 2: sendSshPassword thành công nhưng đối soát GET báo passwordWrong=true
      repo.nextPasswordError = null;
      repo.sessionsOnServer = const [
        SshTerminalSession(
          sessionId: 'ssh-1-99',
          hostId: 1,
          hostName: 'Máy này',
          startedAt: '2026-12-24T00:00:00Z',
          awaitingPassword: true,
          passwordWrong: true,
          passwordKind: 'sudo',
        ),
      ];

      await tester.tap(find.byKey(const Key('terminal-password-submit')));
      await tester.pumpAndSettle();

      expect(find.text('Đang gửi…'), findsNothing);
      expect(
        find.byKey(const Key('terminal-inline-password-bar')),
        findsOneWidget,
      );
      expect(
        find.text('Mật khẩu không đúng, vui lòng nhập lại.'),
        findsOneWidget,
      );
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('terminal-password-input')))
            .enabled,
        isTrue,
      );
    },
  );

  testWidgets('nhận SshPasswordRequest(awaiting: false) thì thanh tự thu gọn', (
    tester,
  ) async {
    final repo = _FakeSshRepository();
    addTearDown(repo.dispose);

    await tester.pumpWidget(
      _wrapPanel(
        SshTerminalPanel(
          hostId: 1,
          hostName: 'Máy này',
          hostAddress: 'john@127.0.0.1:22',
          sshRepository: repo,
        ),
        disableAnimations: true,
      ),
    );
    await tester.pump();

    repo.passwordController.add(
      const SshPasswordRequest(
        sessionId: 'ssh-1-99',
        hostName: 'Máy này',
        wrong: false,
        kind: 'sudo',
        awaiting: true,
      ),
    );
    await tester.pump();
    expect(
      find.byKey(const Key('terminal-inline-password-bar')),
      findsOneWidget,
    );

    repo.passwordController.add(
      const SshPasswordRequest(
        sessionId: 'ssh-1-99',
        hostName: 'Máy này',
        wrong: false,
        kind: 'sudo',
        awaiting: false,
      ),
    );
    await tester.pump();
    // Giảm chuyển động (Duration.zero) -> thu gọn ngay trong 1 frame
    expect(find.byKey(const Key('terminal-inline-password-bar')), findsNothing);
  });

  testWidgets('bấm Hủy gửi Ctrl+C (0x03) vào sendSshInput và thu gọn thanh', (
    tester,
  ) async {
    final repo = _FakeSshRepository();
    addTearDown(repo.dispose);

    await tester.pumpWidget(
      _wrapPanel(
        SshTerminalPanel(
          hostId: 1,
          hostName: 'Máy này',
          hostAddress: 'john@127.0.0.1:22',
          sshRepository: repo,
        ),
      ),
    );
    await tester.pumpAndSettle();

    repo.passwordController.add(
      const SshPasswordRequest(
        sessionId: 'ssh-1-99',
        hostName: 'Máy này',
        wrong: false,
        kind: 'sudo',
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('terminal-inline-password-bar')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const Key('terminal-password-cancel')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('terminal-inline-password-bar')), findsNothing);
    expect(repo.sentInputs, hasLength(1));
    expect(repo.sentInputs.single.sessionId, 'ssh-1-99');
    expect(repo.sentInputs.single.bytes, const [0x03]);
  });

  testWidgets(
    'showRunCommandDialog truyền workingDirectory và serverAddress xuống SshTerminalPanel',
    (tester) async {
      final repo = _FakeSshRepository();
      addTearDown(repo.dispose);

      await tester.pumpWidget(
        _wrapPanel(
          Builder(
            builder: (context) => Center(
              child: TextButton(
                onPressed: () => showRunCommandDialog(
                  context,
                  serverAddress: 'http://127.0.0.1:8787',
                  command: 'sudo ls -la',
                  workingDirectory: '/home/john/workspace/demo',
                  sshRepository: repo,
                ),
                child: const Text('Run'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Run'));
      await tester.pumpAndSettle();

      expect(repo.lastOpenCwd, '/home/john/workspace/demo');
      expect(find.byKey(const Key('terminal-cwd-label')), findsOneWidget);
      expect(find.text('/home/john/workspace/demo'), findsOneWidget);
      expect(
        find.text(
          'Đang chạy lệnh trên máy server. Khi cần mật khẩu sudo, thanh nhập mật khẩu sẽ hiện ngay phía trên terminal.',
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'attach phiên đang chờ mật khẩu: hiện cwd từ att.cwd và mở lại thanh mật khẩu tại chỗ',
    (tester) async {
      final repo = _FakeSshRepository()
        ..attachResult = const SshTerminalAttachResult(
          ok: true,
          sessionId: 'ssh-attach-7',
          hostName: 'Máy này',
          buffer: [],
          error: '',
          cwd: '/opt/my-service',
          awaitingPassword: true,
          passwordWrong: false,
          passwordKind: 'sudo',
        );
      addTearDown(repo.dispose);

      await tester.pumpWidget(
        _wrapPanel(
          SshTerminalPanel(
            hostId: 1,
            hostName: 'Máy này',
            hostAddress: 'john@127.0.0.1:22',
            sessionId: 'ssh-attach-7',
            serverAddress: 'http://127.0.0.1:8787',
            sshRepository: repo,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byKey(const Key('terminal-cwd-label')), findsOneWidget);
      expect(find.text('/opt/my-service'), findsOneWidget);
      expect(
        find.byKey(const Key('terminal-inline-password-bar')),
        findsOneWidget,
      );
      expect(find.text('Lệnh sudo đang chờ mật khẩu'), findsOneWidget);

      // Khi sendSshPassword lỗi nhưng đối soát GET thấy phiên đã không còn chờ mật khẩu -> tự thu gọn
      repo.nextPasswordError = 'Phiên không còn chờ mật khẩu';
      repo.sessionsOnServer = const [
        SshTerminalSession(
          sessionId: 'ssh-attach-7',
          hostId: 1,
          hostName: 'Máy này',
          startedAt: '2026-12-24T00:00:00Z',
          cwd: '/opt/my-service',
          awaitingPassword: false,
        ),
      ];

      await tester.enterText(
        find.byKey(const Key('terminal-password-input')),
        'pw',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('terminal-password-submit')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('terminal-inline-password-bar')), findsNothing);
    },
  );
}
