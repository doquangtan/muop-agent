import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/accounts_common/presentation/account_widgets.dart';
import 'package:muop_agent/features/codex_auth/domain/codex_auth_entities.dart';
import 'package:muop_agent/features/codex_auth/presentation/codex_auth_section.dart';

const _link =
    'https://auth.openai.com/oauth/authorize?client_id=codex-cli&state=abc123';

CodexAuthState _in({String email = 'dev@example.com', String plan = 'plus'}) =>
    CodexAuthState(
      ok: true,
      loggedIn: true,
      email: email,
      planType: plan,
      loginUrl: '',
      error: '',
      phase: 'logged_in',
    );

CodexAuthState _out({String loginUrl = ''}) => CodexAuthState(
      ok: true,
      loggedIn: false,
      loginUrl: loginUrl,
      error: '',
      phase: loginUrl.isEmpty ? 'logged_out' : 'waiting_login',
    );

/// Repository giả: trả kết quả đã định sẵn, ghi lại lời gọi, và cho phát `codex:auth:update` như socket.
class _FakeCodexAuthRepository implements CodexAuthRepository {
  _FakeCodexAuthRepository({required this.status});

  /// Trạng thái server trả khi đối soát (`GET /api/codex/auth/status`)
  CodexAuthState status;

  /// Nếu đặt, lời gọi sẽ chờ completer này (để kiểm tra trạng thái bận)
  Completer<CodexAuthState>? startGate;
  Completer<CodexAuthState>? logoutGate;

  CodexAuthState? startResult;
  CodexAuthState? logoutResult;

  /// Đặt `true` để fetchStatus (socket) và fetchStatusRest (REST) đều lỗi, mô phỏng server không trả lời
  bool serverDown = false;

  final calls = <String>[];
  final _updates = StreamController<CodexAuthState>.broadcast();

  /// Giả lập server đẩy `codex:auth:update`
  void emit(CodexAuthState state) => _updates.add(state);

  Future<void> dispose() => _updates.close();

  @override
  Stream<CodexAuthState> get updates => _updates.stream;

  @override
  Future<CodexAuthState> fetchStatus() async {
    calls.add('status');
    if (serverDown) {
      return CodexAuthState.failure('Không gọi được server: timeout');
    }
    return status;
  }

  @override
  Future<CodexAuthState?> fetchStatusRest(String serverAddress) async {
    calls.add('rest-status');
    if (serverDown) return null;
    return status;
  }

  // Mỗi lời gọi ghi trạng thái thật của server (như server làm), để đối soát REST sau thao tác
  // trả đúng kết quả. Kết quả lỗi không đổi trạng thái server.

  @override
  Future<CodexAuthState> startLogin() async {
    calls.add('start');
    final gate = startGate;
    final res =
        gate != null ? await gate.future : (startResult ?? _out(loginUrl: _link));
    if (res.ok) status = res;
    return res;
  }

  @override
  Future<CodexAuthState> cancelLogin() async {
    calls.add('cancel');
    status = _out();
    return status;
  }

  @override
  Future<CodexAuthState> logout() async {
    calls.add('logout');
    final gate = logoutGate;
    final res = gate != null ? await gate.future : (logoutResult ?? _out());
    if (res.ok) status = res;
    return res;
  }
}

Future<void> _pump(WidgetTester tester, CodexAuthRepository repo) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF10A37F),
        brightness: Brightness.light,
      ),
      home: Scaffold(
        body: ListView(
          children: [
            CodexAuthSection(
              serverAddress: 'http://127.0.0.1:8787',
              repository: repo,
            ),
          ],
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('chưa đăng nhập: bấm đăng nhập hiện link, nút mở và sao chép',
      (tester) async {
    final repo = _FakeCodexAuthRepository(status: _out());
    await _pump(tester, repo);

    expect(find.text('Chưa đăng nhập'), findsOneWidget);
    await tester.tap(find.byKey(const Key('codex-login-button')));
    await tester.pumpAndSettle();

    expect(repo.calls, containsAllInOrder(['rest-status', 'start']));
    expect(find.text(_link), findsOneWidget);
    expect(find.byKey(const Key('codex-open-link')), findsOneWidget);
    expect(find.byKey(const Key('codex-copy-link')), findsOneWidget);
    expect(find.byKey(const Key('codex-cancel-login')), findsOneWidget);
  });

  testWidgets('bấm đăng nhập: nút khóa và hiện "Đang tạo link đăng nhập…" trước khi server trả lời',
      (tester) async {
    final repo = _FakeCodexAuthRepository(status: _out())
      ..startGate = Completer<CodexAuthState>();
    await _pump(tester, repo);

    await tester.tap(find.byKey(const Key('codex-login-button')));
    // Không dùng pumpAndSettle: spinner đang chạy khi chờ server
    await tester.pump();

    expect(find.text('Đang tạo link đăng nhập…'), findsOneWidget);
    final button = tester.widget<FilledButton>(
      find.byKey(const Key('codex-login-button')),
    );
    expect(button.onPressed, isNull, reason: 'nút phải khóa khi đang xử lý');

    repo.startGate!.complete(_out(loginUrl: _link));
    // Lời gọi đã hoàn tất: server đã có link, đối soát REST phải thấy link đó
    await tester.pumpAndSettle();

    expect(find.text(_link), findsOneWidget);
    expect(find.text('Đang tạo link đăng nhập…'), findsNothing);
  });

  testWidgets('server từ chối đăng nhập: hiện lỗi tiếng Việt, tắt trạng thái bận',
      (tester) async {
    final repo = _FakeCodexAuthRepository(status: _out())
      ..startResult = CodexAuthState.failure(
        'Không bắt đầu được đăng nhập Codex: codex app-server không chạy',
      );
    await _pump(tester, repo);

    await tester.tap(find.byKey(const Key('codex-login-button')));
    await tester.pumpAndSettle();

    expect(
      find.text('Không bắt đầu được đăng nhập Codex: codex app-server không chạy'),
      findsOneWidget,
    );
    // Không kẹt: nút đăng nhập bấm lại được
    final button = tester.widget<FilledButton>(
      find.byKey(const Key('codex-login-button')),
    );
    expect(button.onPressed, isNotNull);
  });

  testWidgets('đang chờ link: hủy đăng nhập đưa về chưa đăng nhập',
      (tester) async {
    final repo = _FakeCodexAuthRepository(status: _out(loginUrl: _link));
    await _pump(tester, repo);

    expect(find.text(_link), findsOneWidget);
    await tester.tap(find.byKey(const Key('codex-cancel-login')));
    await tester.pumpAndSettle();

    expect(repo.calls, contains('cancel'));
    expect(find.byKey(const Key('codex-login-button')), findsOneWidget);
    expect(find.text(_link), findsNothing);
  });

  testWidgets('đang chờ link → server xác nhận đã đăng nhập: hiện email và gói, có thông báo',
      (tester) async {
    final repo = _FakeCodexAuthRepository(status: _out(loginUrl: _link));
    await _pump(tester, repo);

    // Server đẩy event sau khi người dùng hoàn tất trên trình duyệt
    repo.status = _in(email: 'team@example.com', plan: 'team');
    repo.emit(_in(email: 'team@example.com', plan: 'team'));
    await tester.pumpAndSettle();

    expect(find.text('Đã đăng nhập'), findsOneWidget);
    expect(find.text('team@example.com'), findsOneWidget);
    expect(find.text('TEAM'), findsOneWidget);
    expect(find.text('Đăng xuất'), findsOneWidget);
    expect(find.text('Đã đăng nhập OpenAI Codex'), findsOneWidget);
  });

  testWidgets('đã đăng nhập: bấm đăng xuất có popup xác nhận, Hủy thì không gọi server',
      (tester) async {
    final repo = _FakeCodexAuthRepository(status: _in());
    await _pump(tester, repo);

    expect(find.text('Đã đăng nhập'), findsOneWidget);
    await tester.tap(find.text('Đăng xuất'));
    await tester.pumpAndSettle();

    expect(find.text('Đăng xuất Codex?'), findsOneWidget);
    await tester.tap(find.text('Hủy'));
    await tester.pumpAndSettle();
    expect(repo.calls.contains('logout'), isFalse);
    expect(find.text('Đã đăng nhập'), findsOneWidget);
  });

  testWidgets('đăng xuất thành công: đưa về chưa đăng nhập sau khi server xác nhận',
      (tester) async {
    final repo = _FakeCodexAuthRepository(status: _in())
      ..logoutResult = _out();
    await _pump(tester, repo);

    await tester.tap(find.text('Đăng xuất'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Đăng xuất'));
    await tester.pumpAndSettle();

    expect(repo.calls, contains('logout'));
    expect(find.text('Chưa đăng nhập'), findsOneWidget);
    expect(find.byKey(const Key('codex-login-button')), findsOneWidget);
  });

  testWidgets('đăng xuất lỗi: giữ trạng thái đã đăng nhập và hiện lỗi, không kẹt',
      (tester) async {
    final repo = _FakeCodexAuthRepository(status: _in())
      ..logoutResult = const CodexAuthState(
        ok: false,
        loggedIn: true,
        loginUrl: '',
        error: 'Không đăng xuất được Codex: app-server không trả lời',
        phase: 'failed',
      );
    await _pump(tester, repo);

    await tester.tap(find.text('Đăng xuất'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Đăng xuất'));
    await tester.pumpAndSettle();

    expect(
      find.text('Không đăng xuất được Codex: app-server không trả lời'),
      findsOneWidget,
    );
    // Server vẫn báo đã đăng nhập: giao diện không được đổi theo lỗi
    expect(find.text('Đã đăng nhập'), findsOneWidget);
    expect(find.text('Đăng xuất'), findsOneWidget);
    expect(repo.calls, containsAllInOrder(['logout', 'rest-status']));
  });

  testWidgets('đăng xuất đang chờ: nút bị khóa cho tới khi server trả lời',
      (tester) async {
    final repo = _FakeCodexAuthRepository(status: _in())
      ..logoutGate = Completer<CodexAuthState>();
    await _pump(tester, repo);

    await tester.tap(find.text('Đăng xuất'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Đăng xuất'));
    // Chờ dialog đóng hẳn (không dùng pumpAndSettle: spinner đang chạy khi chờ server)
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(repo.calls, contains('logout'),
        reason: 'bấm xác nhận phải gọi server');
    // Ghi nhận số lần gọi trước khi bấm lại nút đang bận
    final callsBefore = repo.calls.where((c) => c == 'logout').length;

    // Trong lúc chờ, bấm lại không mở popup mới và không gọi server lần nữa
    await tester.tap(find.byType(AccountLogoutButton), warnIfMissed: false);
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('Đăng xuất Codex?'), findsNothing);
    expect(repo.calls.where((c) => c == 'logout').length, callsBefore);

    repo.logoutGate!.complete(_out());
    await tester.pumpAndSettle();
    expect(find.text('Chưa đăng nhập'), findsOneWidget);
  });

  testWidgets('server không trả lời: hiện lỗi tiếng Việt kèm nút thử lại',
      (tester) async {
    final repo = _FakeCodexAuthRepository(status: _out())..serverDown = true;
    await _pump(tester, repo);

    // Server trả lỗi cụ thể thì hiện lỗi đó
    expect(find.text('Không gọi được server: timeout'), findsOneWidget);
    expect(find.text('Thử lại'), findsOneWidget);

    repo.serverDown = false;
    await tester.tap(find.text('Thử lại'));
    await tester.pumpAndSettle();
    expect(find.text('Chưa đăng nhập'), findsOneWidget);
  });

  test('CodexAuthState.fromJson đọc phase, email và gói từ server', () {
    final state = CodexAuthState.fromJson({
      'ok': true,
      'loggedIn': true,
      'email': 'a@b.c',
      'planType': 'pro',
      'loginUrl': '',
      'error': '',
      'phase': 'logged_in',
    });
    expect(state.loggedIn, isTrue);
    expect(state.email, 'a@b.c');
    expect(state.planType, 'pro');
    expect(state.phase, 'logged_in');
    expect(state.awaitingLogin, isFalse);
  });

  test('awaitingLogin đúng khi có link hoặc phase waiting_login', () {
    expect(_out(loginUrl: _link).awaitingLogin, isTrue);
    expect(
      const CodexAuthState(
        ok: true,
        loggedIn: false,
        loginUrl: '',
        error: '',
        phase: 'waiting_login',
      ).awaitingLogin,
      isTrue,
    );
    expect(_out().awaitingLogin, isFalse);
  });
}
