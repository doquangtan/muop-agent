import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/agy_auth/data/agy_sandbox_repository.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_auth_entities.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_auth_repository.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_sandbox_entities.dart';
import 'package:muop_agent/features/agy_auth/presentation/accounts_screen.dart';
import 'package:muop_agent/features/agy_auth/presentation/agy_login_panel.dart';
import 'package:muop_agent/features/agy_auth/presentation/agy_sandbox_section.dart';
import 'package:muop_agent/features/claude_auth/domain/claude_auth_entities.dart';
import 'package:muop_agent/features/claude_auth/domain/claude_auth_repository.dart';
import 'package:muop_agent/features/codex_auth/domain/codex_auth_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_repository.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

const _server = '127.0.0.1:8787';
const _oauthUrl =
    'https://accounts.google.com/o/oauth2/auth?client_id=sbx&state=t9';

AgyAuthState _loggedOutAuth() => const AgyAuthState(
      ok: true,
      loggedIn: false,
      error: '',
      phase: 'logged_out',
    );

AgyAuthState _loggedInAuth() => const AgyAuthState(
      ok: true,
      loggedIn: true,
      error: '',
      phase: 'logged_in',
    );

AgyAuthState _pendingLoginAuth({
  String url = _oauthUrl,
  String stage = 'awaiting_token',
}) =>
    AgyAuthState(
      ok: true,
      loggedIn: false,
      error: '',
      phase: 'login_terminal',
      sshSessionId: 'sid-sb-1',
      sshHostId: 6,
      loginUrl: url,
      loginStage: stage,
    );

QuotaReport _sampleQuota(double pct) => QuotaReport(
      provider: kQuotaProviderAgy,
      groups: [
        ModelQuotaGroup(
          displayName: 'Gemini Models',
          description: '',
          buckets: [
            ModelQuotaBucket(
              bucketId: 'agy-weekly',
              displayName: 'Weekly',
              description: '',
              window: 'weekly',
              remainingFraction: pct / 100.0,
              remainingPercent: pct,
              resetTime: '2026-12-28T10:00:00Z',
            ),
          ],
        ),
      ],
    );

class _FakeSandboxRepo
    implements AgySandboxRepository, AgySandboxSharingRepository {
  _FakeSandboxRepo({
    this.availability = const AgySandboxAvailability(
      supported: true,
      bwrapPath: '/usr/bin/bwrap',
    ),
    List<AgySandboxAccount>? initialAccounts,
    Map<String, AgyAuthState>? initialAuth,
    Map<String, QuotaReport?>? initialQuotas,
  })  : accounts = List<AgySandboxAccount>.of(initialAccounts ?? const []),
        authByAccount = Map<String, AgyAuthState>.of(initialAuth ?? const {}),
        quotasByAccount =
            Map<String, QuotaReport?>.of(initialQuotas ?? const {});

  AgySandboxAvailability availability;
  List<AgySandboxAccount> accounts;
  final Map<String, AgyAuthState> authByAccount;
  final Map<String, QuotaReport?> quotasByAccount;
  final calls = <String>[];
  String? lastSubmittedCode;

  Future<AgySandboxResult<AgySandboxAccount>> Function(String label)? onCreate;
  Future<AgySandboxResult<AgySandboxAccount>> Function(
    String accountId,
    String label,
  )? onRename;
  Future<AgySandboxResult<AgySandboxAccount>> Function(
    String accountId, {
    bool? shareGit,
    bool? shareSsh,
  })? onSetSharing;
  Future<AgySandboxResult<void>> Function(String accountId)? onDelete;
  Future<AgyAuthState> Function(String accountId)? onStartLogin;
  Future<AgyAuthState> Function(String accountId, String code)? onSubmitCode;
  Future<AgyAuthState> Function(String accountId)? onCancelLogin;
  Future<AgyAuthState> Function(String accountId)? onLogout;

  final _authUpdates = StreamController<AgySandboxAuthUpdate>.broadcast();
  final _reconnects = StreamController<void>.broadcast();

  void emitAuthUpdate(String accountId, AgyAuthState state) {
    authByAccount[accountId] = state;
    _authUpdates.add(AgySandboxAuthUpdate(accountId: accountId, state: state));
  }

  Future<void> dispose() async {
    await _authUpdates.close();
    await _reconnects.close();
  }

  @override
  Stream<AgySandboxAuthUpdate> get authUpdates => _authUpdates.stream;

  @override
  Stream<void> get reconnectEvents => _reconnects.stream;

  @override
  Future<AgySandboxResult<AgySandboxAvailability>> fetchAvailability(
    String serverAddress,
  ) async {
    calls.add('availability');
    return AgySandboxResult.success(availability);
  }

  @override
  Future<AgySandboxResult<List<AgySandboxAccount>>> listAccounts(
    String serverAddress,
  ) async {
    calls.add('list');
    return AgySandboxResult.success(List<AgySandboxAccount>.of(accounts));
  }

  @override
  Future<AgySandboxResult<AgySandboxAccount>> createAccount(
    String serverAddress,
    String label,
  ) async {
    calls.add('create:$label');
    if (onCreate != null) return onCreate!(label);
    final acc = AgySandboxAccount(
      id: 'sb-${accounts.length + 1}',
      label: label,
    );
    accounts = [...accounts, acc];
    return AgySandboxResult.success(acc);
  }

  @override
  Future<AgySandboxResult<AgySandboxAccount>> renameAccount(
    String serverAddress,
    String accountId,
    String label,
  ) async {
    calls.add('rename:$accountId:$label');
    if (onRename != null) return onRename!(accountId, label);
    final idx = accounts.indexWhere((a) => a.id == accountId);
    if (idx < 0) return AgySandboxResult.failure('Không tìm thấy tài khoản');
    final updated = accounts[idx].copyWith(label: label);
    accounts = [
      for (var i = 0; i < accounts.length; i++)
        i == idx ? updated : accounts[i],
    ];
    return AgySandboxResult.success(updated);
  }

  @override
  Future<AgySandboxResult<AgySandboxAccount>> setSharing(
    String serverAddress,
    String accountId, {
    bool? shareGit,
    bool? shareSsh,
  }) async {
    calls.add('setSharing:$accountId:git=$shareGit:ssh=$shareSsh');
    if (onSetSharing != null) {
      return onSetSharing!(accountId, shareGit: shareGit, shareSsh: shareSsh);
    }
    final idx = accounts.indexWhere((a) => a.id == accountId);
    if (idx < 0) return AgySandboxResult.failure('Không tìm thấy tài khoản');
    final updated = accounts[idx].copyWith(
      shareGit: shareGit,
      shareSsh: shareSsh,
    );
    accounts = [
      for (var i = 0; i < accounts.length; i++)
        i == idx ? updated : accounts[i],
    ];
    return AgySandboxResult.success(updated);
  }

  @override
  Future<AgySandboxResult<void>> deleteAccount(
    String serverAddress,
    String accountId,
  ) async {
    calls.add('delete:$accountId');
    if (onDelete != null) return onDelete!(accountId);
    accounts = accounts.where((a) => a.id != accountId).toList();
    authByAccount.remove(accountId);
    quotasByAccount.remove(accountId);
    return AgySandboxResult.success(null);
  }

  @override
  Future<AgyAuthState> fetchAuthStatus(
    String serverAddress,
    String accountId,
  ) async {
    calls.add('authStatus:$accountId');
    return authByAccount[accountId] ?? _loggedOutAuth();
  }

  @override
  Future<AgyAuthState> startLogin(
    String serverAddress,
    String accountId,
  ) async {
    calls.add('startLogin:$accountId');
    if (onStartLogin != null) return onStartLogin!(accountId);
    final st = _pendingLoginAuth();
    authByAccount[accountId] = st;
    return st;
  }

  @override
  Future<AgyAuthState> submitCode(
    String serverAddress,
    String accountId,
    String code,
  ) async {
    calls.add('submitCode:$accountId');
    lastSubmittedCode = code;
    if (onSubmitCode != null) return onSubmitCode!(accountId, code);
    final st = _pendingLoginAuth(stage: 'verifying');
    authByAccount[accountId] = st;
    return st;
  }

  @override
  Future<AgyAuthState> cancelLogin(
    String serverAddress,
    String accountId,
  ) async {
    calls.add('cancelLogin:$accountId');
    if (onCancelLogin != null) return onCancelLogin!(accountId);
    final st = _loggedOutAuth();
    authByAccount[accountId] = st;
    return st;
  }

  @override
  Future<AgyAuthState> logout(
    String serverAddress,
    String accountId,
  ) async {
    calls.add('logout:$accountId');
    if (onLogout != null) return onLogout!(accountId);
    final st = _loggedOutAuth();
    authByAccount[accountId] = st;
    accounts = accounts
        .map(
          (a) => a.id == accountId
              ? a.copyWith(loggedIn: false, email: '', plan: '')
              : a,
        )
        .toList();
    return st;
  }

  @override
  Future<QuotaReport?> fetchQuota(
    String serverAddress,
    String accountId,
  ) async {
    calls.add('quota:$accountId');
    return quotasByAccount[accountId];
  }
}

class _StubAgyRepo implements AgyAuthRepository {
  @override
  Stream<AgyAuthState> get updates => const Stream.empty();

  @override
  Future<AgyAuthState> fetchStatus() async => _loggedInAuth();

  @override
  Future<AgyAuthState> checkStatus() async => _loggedInAuth();

  @override
  Future<AccountsStatus> fetchAccounts() async => const AccountsStatus(
        agyLoggedIn: true,
        agyEmail: 'main@example.com',
        agyPlan: 'Pro',
        claudeLoggedIn: false,
        claudePlan: '',
      );

  @override
  Future<AgyAuthState> logout() async => _loggedOutAuth();

  @override
  Future<AgyAuthState> startLogin() async => _loggedOutAuth();

  @override
  Future<AgyAuthState> submitCode(String code) async => _loggedOutAuth();

  @override
  Future<AgyAuthState> cancelLogin() async => _loggedOutAuth();
}

class _StubClaudeRepo implements ClaudeAuthRepository {
  @override
  Stream<ClaudeAuthState> get updates => const Stream.empty();

  @override
  Future<ClaudeAuthState> fetchStatus() async => const ClaudeAuthState(
        ok: true,
        loggedIn: false,
        email: '',
        subscriptionType: '',
        loginUrl: '',
        error: '',
      );

  @override
  Future<ClaudeAuthState> logout() => fetchStatus();

  @override
  Future<ClaudeAuthState> startLogin() => fetchStatus();

  @override
  Future<ClaudeAuthState> submitCode(String code) => fetchStatus();

  @override
  Future<ClaudeAuthState> cancelLogin() => fetchStatus();
}

class _StubCodexRepo implements CodexAuthRepository {
  @override
  Stream<CodexAuthState> get updates => const Stream.empty();

  @override
  Future<CodexAuthState?> fetchStatusRest(String serverAddress) async =>
      const CodexAuthState(
        ok: true,
        loggedIn: false,
        loginUrl: '',
        error: '',
        phase: 'logged_out',
      );

  @override
  Future<CodexAuthState> fetchStatus() async => const CodexAuthState(
        ok: true,
        loggedIn: false,
        loginUrl: '',
        error: '',
        phase: 'logged_out',
      );

  @override
  Future<CodexAuthState> startLogin() => fetchStatus();

  @override
  Future<CodexAuthState> cancelLogin() => fetchStatus();

  @override
  Future<CodexAuthState> logout() => fetchStatus();
}

class _StubQuotaRepo implements QuotaRepository {
  @override
  Future<QuotaSnapshot?> fetchAll(String address) async => null;

  @override
  Future<QuotaReport?> fetchProvider(String address, String provider) async =>
      null;
}

Future<void> _pumpSection(
  WidgetTester tester,
  _FakeSandboxRepo repo, {
  bool settle = true,
  bool disableAnimations = false,
}) async {
  addTearDown(repo.dispose);
  Widget child = Scaffold(
    body: SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: AgySandboxSection(
        serverAddress: _server,
        repository: repo,
      ),
    ),
  );
  if (disableAnimations) {
    child = MediaQuery(
      data: const MediaQueryData(disableAnimations: true),
      child: child,
    );
  }
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF00897B),
        brightness: Brightness.dark,
      ),
      home: child,
    ),
  );
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
  }
}

void main() {
  test('parseAuthUpdate lọc đúng event có accountId và bỏ qua tài khoản chính', () {
    expect(
      AgySandboxRepositoryImpl.parseAuthUpdate({'ok': true, 'loggedIn': true}),
      isNull,
    );
    expect(
      AgySandboxRepositoryImpl.parseAuthUpdate(
        {'accountId': '   ', 'ok': true, 'loggedIn': false},
      ),
      isNull,
    );
    final parsed = AgySandboxRepositoryImpl.parseAuthUpdate({
      'accountId': 'sb-abc123',
      'ok': true,
      'loggedIn': false,
      'phase': 'login_terminal',
      'loginUrl': _oauthUrl,
    });
    expect(parsed, isNotNull);
    expect(parsed!.accountId, 'sb-abc123');
    expect(parsed.state.loginUrl, _oauthUrl);
  });

  testWidgets('danh sách rỗng: hiện thông báo tiếng Việt và nút Thêm khả dụng', (
    tester,
  ) async {
    final repo = _FakeSandboxRepo();
    await _pumpSection(tester, repo);

    expect(find.text('Tài khoản sandbox'), findsOneWidget);
    expect(find.text('Chưa có tài khoản sandbox nào.'), findsOneWidget);
    final addBtn = tester.widget<ButtonStyleButton>(
      find.byKey(const Key('sandbox-add-button')),
    );
    expect(addBtn.onPressed, isNotNull);
    expect(repo.calls, containsAllInOrder(['availability', 'list']));
  });

  testWidgets('thêm tài khoản: khóa nút + Đang tạo… ngay lập tức, đối soát GET rồi hiện dòng mới', (
    tester,
  ) async {
    final createCompleter = Completer<AgySandboxResult<AgySandboxAccount>>();
    final repo = _FakeSandboxRepo();
    repo.onCreate = (label) => createCompleter.future;

    await _pumpSection(tester, repo);

    await tester.tap(find.byKey(const Key('sandbox-add-button')));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const Key('sandbox-label-field')),
      'Công việc',
    );
    await tester.tap(find.byKey(const Key('sandbox-label-confirm')));
    await tester.pump();
    // Chờ hộp thoại đóng hẳn (createCompleter vẫn đang chờ server)
    await tester.pump(const Duration(milliseconds: 250));

    // Phản hồi ngay trước khi server xác nhận: nút bị khóa và hiện 'Đang tạo…'
    expect(find.text('Đang tạo…'), findsOneWidget);
    final busyBtn = tester.widget<ButtonStyleButton>(
      find.byKey(const Key('sandbox-add-button')),
    );
    expect(busyBtn.onPressed, isNull);
    // Không thêm lạc quan trước khi server xác nhận
    expect(find.text('Công việc'), findsNothing);
    expect(find.text('Chưa có tài khoản sandbox nào.'), findsOneWidget);

    const created = AgySandboxAccount(id: 'sb-work', label: 'Công việc');
    repo.accounts = [created];
    createCompleter.complete(AgySandboxResult.success(created));
    await tester.pumpAndSettle();

    expect(find.text('Đang tạo…'), findsNothing);
    expect(find.text('Thêm tài khoản sandbox'), findsOneWidget);
    expect(find.text('Công việc'), findsOneWidget);
    expect(find.text('Chưa đăng nhập'), findsOneWidget);
    expect(find.text('Hub chưa chạy'), findsOneWidget);
    // Đã đối soát bằng GET listAccounts sau khi tạo
    expect(repo.calls.where((c) => c == 'list').length, 2);
  });

  testWidgets('đăng nhập hiện link và ô mã (AgyLoginPanel), gửi mã và nhận socket update', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(900, 1200);
    addTearDown(tester.view.resetPhysicalSize);

    final startCompleter = Completer<AgyAuthState>();
    const acc = AgySandboxAccount(id: 'sb-1', label: 'Tài khoản phụ');
    final repo = _FakeSandboxRepo(initialAccounts: [acc]);
    repo.onStartLogin = (_) => startCompleter.future;

    await _pumpSection(tester, repo);

    await tester.tap(find.byKey(const Key('sandbox-login-sb-1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // Phản hồi bận ngay và khóa nút trên dòng
    expect(find.text('Đang bắt đầu đăng nhập…'), findsOneWidget);
    final renameBtn = tester.widget<ButtonStyleButton>(
      find.byKey(const Key('sandbox-rename-sb-1')),
    );
    expect(renameBtn.onPressed, isNull);

    final pending = _pendingLoginAuth();
    repo.authByAccount['sb-1'] = pending;
    startCompleter.complete(pending);
    await tester.pumpAndSettle();

    // Tái dùng AgyLoginPanel: hiện đủ link, nút Mở link, Sao chép và ô Mã xác thực
    expect(find.byType(AgyLoginPanel), findsOneWidget);
    expect(
      find.byWidgetPredicate((w) => w is SelectableText && w.data == _oauthUrl),
      findsOneWidget,
    );
    expect(find.text('Mở link'), findsOneWidget);
    expect(find.text('Sao chép'), findsOneWidget);
    expect(find.widgetWithText(TextField, 'Mã xác thực'), findsOneWidget);
    // Có đối soát GET authStatus sau startLogin
    expect(repo.calls.where((c) => c == 'authStatus:sb-1').length, 2);

    // Gửi mã xác thực
    await tester.enterText(
      find.widgetWithText(TextField, 'Mã xác thực'),
      '  4/0CODE-SBX  ',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Xác nhận'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(repo.lastSubmittedCode, '4/0CODE-SBX');
    expect(repo.calls, contains('submitCode:sb-1'));

    // Server đẩy socket agy:auth:update có accountId -> chuyển sang Đã đăng nhập + hiện email/gói/hub/quota
    repo.accounts = [
      const AgySandboxAccount(
        id: 'sb-1',
        label: 'Tài khoản phụ',
        email: 'sub@example.com',
        plan: 'Pro',
        loggedIn: true,
        hubRunning: true,
      ),
    ];
    repo.quotasByAccount['sb-1'] = _sampleQuota(78);
    repo.emitAuthUpdate('sb-1', _loggedInAuth());
    await tester.pumpAndSettle();

    expect(find.byType(AgyLoginPanel), findsNothing);
    expect(find.text('Đã đăng nhập'), findsOneWidget);
    expect(find.text('sub@example.com'), findsOneWidget);
    expect(find.text('PRO'), findsOneWidget);
    expect(find.text('Hub đang chạy'), findsOneWidget);
    expect(find.text('78%'), findsOneWidget);
    expect(find.byKey(const Key('sandbox-logout-sb-1')), findsOneWidget);
  });

  testWidgets('mở lại màn vẫn thấy đúng trạng thái đăng nhập đang chờ từ GET auth/status', (
    tester,
  ) async {
    const acc = AgySandboxAccount(id: 'sb-resume', label: 'Chờ đăng nhập');
    final repo = _FakeSandboxRepo(
      initialAccounts: [acc],
      initialAuth: {'sb-resume': _pendingLoginAuth()},
    );

    await _pumpSection(tester, repo);

    expect(find.byType(AgyLoginPanel), findsOneWidget);
    expect(
      find.byWidgetPredicate((w) => w is SelectableText && w.data == _oauthUrl),
      findsOneWidget,
    );
    expect(find.widgetWithText(TextField, 'Mã xác thực'), findsOneWidget);
    expect(repo.calls, contains('authStatus:sb-resume'));
  });

  testWidgets('xóa có hộp xác nhận giải thích dữ liệu bị xóa, bận rồi đối soát GET', (
    tester,
  ) async {
    final deleteCompleter = Completer<AgySandboxResult<void>>();
    const acc = AgySandboxAccount(id: 'sb-del', label: 'Tài khoản cũ');
    final repo = _FakeSandboxRepo(initialAccounts: [acc]);
    repo.onDelete = (_) => deleteCompleter.future;

    await _pumpSection(tester, repo);

    await tester.tap(find.byKey(const Key('sandbox-delete-sb-del')));
    await tester.pumpAndSettle();

    // Hộp xác nhận giải thích rõ dữ liệu của tài khoản sẽ bị xóa
    expect(find.text('Xóa tài khoản sandbox?'), findsOneWidget);
    expect(find.textContaining('toàn bộ dữ liệu riêng trong sandbox'), findsOneWidget);
    expect(find.textContaining('không ảnh hưởng tới tài khoản chính'), findsOneWidget);

    // Bấm Hủy thì không gọi xóa
    await tester.tap(find.text('Hủy'));
    await tester.pumpAndSettle();
    expect(repo.calls.where((c) => c.startsWith('delete:')), isEmpty);
    expect(find.text('Tài khoản cũ'), findsOneWidget);

    // Mở lại hộp xác nhận và xác nhận xóa
    await tester.tap(find.byKey(const Key('sandbox-delete-sb-del')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sandbox-delete-confirm')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // Đang bận: hiện 'Đang xóa…', khóa nút, chưa xóa lạc quan
    expect(find.text('Đang xóa…'), findsOneWidget);
    expect(find.text('Tài khoản cũ'), findsOneWidget);
    final deleteBtn = tester.widget<ButtonStyleButton>(
      find.byKey(const Key('sandbox-delete-sb-del')),
    );
    expect(deleteBtn.onPressed, isNull);

    // Server xác nhận xóa -> đối soát GET -> dòng biến mất
    repo.accounts = [];
    deleteCompleter.complete(AgySandboxResult.success(null));
    await tester.pumpAndSettle();

    expect(find.text('Tài khoản cũ'), findsNothing);
    expect(find.text('Chưa có tài khoản sandbox nào.'), findsOneWidget);
    expect(repo.calls, contains('delete:sb-del'));
    expect(repo.calls.where((c) => c == 'list').length, 2);
  });

  testWidgets('supported=false (thiếu bwrap): hiện thẻ giải thích tiếng Việt và khóa nút Thêm', (
    tester,
  ) async {
    const reason =
        'Không tìm thấy bwrap. Cài gói bubblewrap (ví dụ `sudo apt install bubblewrap`) rồi thử lại';
    final repo = _FakeSandboxRepo(
      availability: const AgySandboxAvailability(
        supported: false,
        reason: reason,
      ),
    );

    await _pumpSection(tester, repo, disableAnimations: true);

    expect(find.text('Tài khoản sandbox'), findsOneWidget);
    expect(find.byKey(const Key('agy-sandbox-unsupported-card')), findsOneWidget);
    expect(find.text('Chưa dùng được tài khoản sandbox'), findsOneWidget);
    expect(find.text(reason), findsOneWidget);
    final addBtn = tester.widget<ButtonStyleButton>(
      find.byKey(const Key('sandbox-add-button')),
    );
    expect(addBtn.onPressed, isNull);
  });

  testWidgets('server không phải Linux: ẩn hoàn toàn mục Tài khoản sandbox', (
    tester,
  ) async {
    final repo = _FakeSandboxRepo(
      availability: const AgySandboxAvailability(
        supported: false,
        reason: 'Sandbox chỉ hỗ trợ Linux',
      ),
    );

    await _pumpSection(tester, repo);

    expect(find.byKey(const Key('agy-sandbox-hidden-non-linux')), findsOneWidget);
    expect(find.text('Tài khoản sandbox'), findsNothing);
    expect(find.byKey(const Key('sandbox-add-button')), findsNothing);
  });

  testWidgets('tích hợp trong AccountsScreen cột Antigravity: đổi tên và hiển thị đúng', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1280, 960);
    addTearDown(tester.view.resetPhysicalSize);

    final sandboxRepo = _FakeSandboxRepo(
      initialAccounts: const [
        AgySandboxAccount(
          id: 'sb-team',
          label: 'Nhóm dự án',
          email: 'team@example.com',
          plan: 'Ultra',
          loggedIn: true,
          hubRunning: true,
        ),
      ],
      initialAuth: {'sb-team': _loggedInAuth()},
      initialQuotas: {'sb-team': _sampleQuota(64)},
    );
    addTearDown(sandboxRepo.dispose);

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: buildAppTheme(
            seedColor: const Color(0xFF00897B),
            brightness: Brightness.light,
          ),
          home: AccountsScreen(
            repository: _StubAgyRepo(),
            sandboxRepository: sandboxRepo,
            claudeRepository: _StubClaudeRepo(),
            codexRepository: _StubCodexRepo(),
            quotaRepository: _StubQuotaRepo(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Antigravity (agy)'), findsOneWidget);
    expect(find.text('Tài khoản sandbox'), findsOneWidget);
    expect(find.text('Nhóm dự án'), findsOneWidget);
    expect(find.text('team@example.com'), findsOneWidget);
    expect(find.text('ULTRA'), findsOneWidget);
    expect(find.text('64%'), findsOneWidget);

    // Đổi tên tài khoản sandbox
    final renameBtn = find.byKey(const Key('sandbox-rename-sb-team'));
    await tester.ensureVisible(renameBtn);
    await tester.pumpAndSettle();
    await tester.tap(renameBtn);
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const Key('sandbox-label-field')),
      'Nhóm mới',
    );
    await tester.tap(find.byKey(const Key('sandbox-label-confirm')));
    await tester.pumpAndSettle();

    expect(find.text('Nhóm mới'), findsOneWidget);
    expect(sandboxRepo.calls, contains('rename:sb-team:Nhóm mới'));
  });

  testWidgets('đăng xuất tài khoản sandbox: qua hộp xác nhận, bận rồi đối soát GET và ẩn quota', (
    tester,
  ) async {
    final logoutCompleter = Completer<AgyAuthState>();
    const acc = AgySandboxAccount(
      id: 'sb-out',
      label: 'Tài khoản chính phụ',
      email: 'out@example.com',
      plan: 'Pro',
      loggedIn: true,
      hubRunning: true,
    );
    final repo = _FakeSandboxRepo(
      initialAccounts: [acc],
      initialAuth: {'sb-out': _loggedInAuth()},
      initialQuotas: {'sb-out': _sampleQuota(82)},
    );
    repo.onLogout = (_) => logoutCompleter.future;

    await _pumpSection(tester, repo);

    expect(find.text('out@example.com'), findsOneWidget);
    expect(find.text('82%'), findsOneWidget);

    await tester.tap(find.byKey(const Key('sandbox-logout-sb-out')));
    await tester.pumpAndSettle();

    expect(find.text('Đăng xuất tài khoản sandbox?'), findsOneWidget);
    await tester.tap(find.byKey(const Key('sandbox-logout-confirm')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    expect(find.text('Đang đăng xuất…'), findsOneWidget);

    repo.authByAccount['sb-out'] = _loggedOutAuth();
    repo.accounts = [acc.copyWith(loggedIn: false, email: '', plan: '', hubRunning: false)];
    logoutCompleter.complete(_loggedOutAuth());
    await tester.pumpAndSettle();

    expect(find.text('Chưa đăng nhập'), findsOneWidget);
    expect(find.text('out@example.com'), findsNothing);
    expect(find.text('82%'), findsNothing);
    expect(find.byKey(const Key('sandbox-login-sb-out')), findsOneWidget);
    expect(repo.calls, contains('logout:sb-out'));
    expect(repo.calls.where((c) => c == 'authStatus:sb-out').length, 2);
  });

  test('AgySandboxAccount.fromJson tương thích JSON server cũ và parse đúng cờ mới', () {
    final legacy = AgySandboxAccount.fromJson(const {
      'id': 'sb-old',
      'label': 'Server cũ',
      'email': 'old@example.com',
      'plan': 'Pro',
      'loggedIn': true,
      'hubRunning': false,
      'enabled': true,
    });
    expect(legacy.shareGit, isFalse);
    expect(legacy.shareSsh, isFalse);
    expect(legacy.keyringReady, isTrue);

    final modern = AgySandboxAccount.fromJson(const {
      'id': 'sb-new',
      'label': 'Server mới',
      'shareGit': true,
      'shareSsh': true,
      'keyringReady': false,
    });
    expect(modern.shareGit, isTrue);
    expect(modern.shareSsh, isTrue);
    expect(modern.keyringReady, isFalse);

    final copied = legacy.copyWith(
      shareGit: true,
      shareSsh: true,
      keyringReady: false,
    );
    expect(copied.shareGit, isTrue);
    expect(copied.shareSsh, isTrue);
    expect(copied.keyringReady, isFalse);
  });

  testWidgets(
    'công tắc Git/SSH mặc định tắt, bật/tắt bận ngay rồi đổi sau xác nhận server + đối soát GET',
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(900, 1200);
      addTearDown(tester.view.resetPhysicalSize);

      final gitOnCompleter = Completer<AgySandboxResult<AgySandboxAccount>>();
      final sshOffCompleter = Completer<AgySandboxResult<AgySandboxAccount>>();
      const initial = AgySandboxAccount(id: 'sb-share', label: 'Dev');
      final repo = _FakeSandboxRepo(initialAccounts: [initial]);
      repo.onSetSharing = (id, {shareGit, shareSsh}) {
        if (shareGit == true) return gitOnCompleter.future;
        if (shareSsh == false) return sshOffCompleter.future;
        final updated = repo.accounts.first.copyWith(
          shareGit: shareGit,
          shareSsh: shareSsh,
        );
        repo.accounts = [updated];
        return Future.value(AgySandboxResult.success(updated));
      };

      await _pumpSection(tester, repo);

      // Hai nhãn và ghi chú rủi ro hiển thị; cả hai công tắc mặc định tắt
      expect(find.text('Dùng thông tin Git của máy (chỉ đọc)'), findsOneWidget);
      expect(find.text('Dùng khóa SSH của máy (chỉ đọc)'), findsOneWidget);
      expect(find.textContaining('~/.git-credentials'), findsOneWidget);
      expect(find.textContaining('~/.ssh'), findsOneWidget);

      final gitSwitchKey = const Key('sandbox-share-git-sb-share');
      final sshSwitchKey = const Key('sandbox-share-ssh-sb-share');
      expect(tester.widget<Switch>(find.byKey(gitSwitchKey)).value, isFalse);
      expect(tester.widget<Switch>(find.byKey(sshSwitchKey)).value, isFalse);

      // Bấm bật chia sẻ Git -> bận ngay, khóa cả hai công tắc, KHÔNG bật lạc quan
      await tester.tap(find.byKey(gitSwitchKey));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('Đang bật chia sẻ Git…'), findsOneWidget);
      expect(
        find.byKey(const Key('sandbox-share-git-busy-sb-share')),
        findsOneWidget,
      );
      expect(tester.widget<Switch>(find.byKey(gitSwitchKey)).value, isFalse);
      expect(tester.widget<Switch>(find.byKey(gitSwitchKey)).onChanged, isNull);
      expect(tester.widget<Switch>(find.byKey(sshSwitchKey)).onChanged, isNull);

      // Server xác nhận bật shareGit -> đối soát GET -> mở khóa và chuyển sang bật
      final withGit = initial.copyWith(shareGit: true);
      repo.accounts = [withGit];
      gitOnCompleter.complete(AgySandboxResult.success(withGit));
      await tester.pumpAndSettle();

      expect(find.text('Đang bật chia sẻ Git…'), findsNothing);
      expect(
        find.byKey(const Key('sandbox-share-git-busy-sb-share')),
        findsNothing,
      );
      expect(tester.widget<Switch>(find.byKey(gitSwitchKey)).value, isTrue);
      expect(
        tester.widget<Switch>(find.byKey(gitSwitchKey)).onChanged,
        isNotNull,
      );
      expect(tester.widget<Switch>(find.byKey(sshSwitchKey)).value, isFalse);
      expect(repo.calls, contains('setSharing:sb-share:git=true:ssh=null'));
      expect(repo.calls.where((c) => c == 'list').length, 2);

      // Bật SSH (hoàn thành ngay), rồi tắt SSH có trạng thái bận
      await tester.tap(find.byKey(sshSwitchKey));
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(find.byKey(sshSwitchKey)).value, isTrue);

      await tester.tap(find.byKey(sshSwitchKey));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('Đang tắt chia sẻ SSH…'), findsOneWidget);
      expect(
        find.byKey(const Key('sandbox-share-ssh-busy-sb-share')),
        findsOneWidget,
      );
      // Chưa tắt lạc quan khi server chưa xác nhận
      expect(tester.widget<Switch>(find.byKey(sshSwitchKey)).value, isTrue);
      expect(tester.widget<Switch>(find.byKey(sshSwitchKey)).onChanged, isNull);

      final withoutSsh = withGit.copyWith(shareSsh: false);
      repo.accounts = [withoutSsh];
      sshOffCompleter.complete(AgySandboxResult.success(withoutSsh));
      await tester.pumpAndSettle();

      expect(find.text('Đang tắt chia sẻ SSH…'), findsNothing);
      expect(tester.widget<Switch>(find.byKey(sshSwitchKey)).value, isFalse);
      expect(
        tester.widget<Switch>(find.byKey(sshSwitchKey)).onChanged,
        isNotNull,
      );
      expect(repo.calls, contains('setSharing:sb-share:git=null:ssh=false'));
      expect(repo.calls.where((c) => c == 'list').length, 4);
    },
  );

  testWidgets(
    'lỗi PATCH chia sẻ git/ssh hiện thông báo tiếng Việt tại chỗ, tắt bận và giữ đúng trạng thái server',
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(900, 1200);
      addTearDown(tester.view.resetPhysicalSize);

      const conflictMsg =
          'Tài khoản đang có lượt chat chạy, hãy dừng lượt đó trước khi đổi chia sẻ git/ssh';
      final failCompleter = Completer<AgySandboxResult<AgySandboxAccount>>();
      const initial = AgySandboxAccount(id: 'sb-err', label: 'Đang chạy');
      final repo = _FakeSandboxRepo(initialAccounts: [initial]);
      repo.onSetSharing = (_, {shareGit, shareSsh}) => failCompleter.future;

      await _pumpSection(tester, repo);

      final sshSwitchKey = const Key('sandbox-share-ssh-sb-err');
      await tester.tap(find.byKey(sshSwitchKey));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('Đang bật chia sẻ SSH…'), findsOneWidget);
      expect(tester.widget<Switch>(find.byKey(sshSwitchKey)).onChanged, isNull);

      failCompleter.complete(AgySandboxResult.failure(conflictMsg));
      await tester.pumpAndSettle();

      expect(find.text(conflictMsg), findsOneWidget);
      expect(find.text('Đang bật chia sẻ SSH…'), findsNothing);
      expect(
        find.byKey(const Key('sandbox-share-ssh-busy-sb-err')),
        findsNothing,
      );
      expect(tester.widget<Switch>(find.byKey(sshSwitchKey)).value, isFalse);
      expect(
        tester.widget<Switch>(find.byKey(sshSwitchKey)).onChanged,
        isNotNull,
      );
      // Vẫn đối soát GET sau lỗi để đảm bảo hiển thị đúng trạng thái thật
      expect(repo.calls.where((c) => c == 'list').length, 2);
    },
  );

  testWidgets(
    'cảnh báo keyringReady=false hiện đúng tại chỗ, ẩn khi keyringReady=true hoặc JSON server cũ',
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(900, 1200);
      addTearDown(tester.view.resetPhysicalSize);

      const expectedWarning =
          'Thiếu gnome-keyring: hub, quota và context của tài khoản này có thể không dùng được';

      final legacyAccount = AgySandboxAccount.fromJson(const {
        'id': 'sb-legacy',
        'label': 'Tài khoản server cũ',
        'loggedIn': true,
        'email': 'legacy@example.com',
      });
      const noKeyringAccount = AgySandboxAccount(
        id: 'sb-nokeyring',
        label: 'Thiếu keyring',
        loggedIn: true,
        email: 'nokeyring@example.com',
        keyringReady: false,
      );

      final repo = _FakeSandboxRepo(
        initialAccounts: [legacyAccount, noKeyringAccount],
        initialAuth: {
          'sb-legacy': _loggedInAuth(),
          'sb-nokeyring': _loggedInAuth(),
        },
      );

      await _pumpSection(tester, repo, disableAnimations: true);

      // Tài khoản thiếu keyring hiện đúng dòng cảnh báo tại chỗ
      expect(
        find.byKey(const Key('sandbox-keyring-warning-sb-nokeyring')),
        findsOneWidget,
      );
      expect(find.text(expectedWarning), findsOneWidget);

      // Tài khoản từ JSON cũ (thiếu keyringReady -> true) không hiện cảnh báo keyring
      expect(
        find.byKey(const Key('sandbox-keyring-warning-sb-legacy')),
        findsNothing,
      );
      // Không đoán hoặc tự hiện nút/nhãn đăng nhập lại cho tài khoản đã đăng nhập
      expect(find.text('Đăng nhập lại'), findsNothing);
    },
  );
}
