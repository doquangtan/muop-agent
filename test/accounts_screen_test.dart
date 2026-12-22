import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_auth_entities.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_auth_repository.dart';
import 'package:muop_agent/features/agy_auth/presentation/accounts_screen.dart';
import 'package:muop_agent/features/claude_auth/domain/claude_auth_entities.dart';
import 'package:muop_agent/features/claude_auth/domain/claude_auth_repository.dart';
import 'package:muop_agent/features/codex_auth/domain/codex_auth_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_repository.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/ssh/presentation/ssh_terminal_panel.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

const _sid = 'sid-accounts-1';
const _link = 'https://accounts.google.com/o/oauth2/auth?state=abc';
const _exitedError =
    'agy đã thoát trước khi đăng nhập. Chưa đăng nhập: bấm Đăng nhập bằng Google để thử lại.';

AgyAuthState _in() => const AgyAuthState(
      ok: true,
      loggedIn: true,
      error: '',
    );

AgyAuthState _out() => const AgyAuthState(
      ok: true,
      loggedIn: false,
      error: '',
    );

/// Terminal đăng nhập đang mở (server trả sau khi bấm đăng nhập)
AgyAuthState _terminal({String loginUrl = '', String stage = ''}) => AgyAuthState(
      ok: true,
      loggedIn: false,
      error: '',
      phase: 'login_terminal',
      sshSessionId: _sid,
      sshHostId: 6,
      loginUrl: loginUrl,
      loginStage: stage,
    );

/// Repository giả: trả về các kết quả đã định sẵn, ghi lại lời gọi, và cho phát event như socket
class _FakeAgyAuthRepository implements AgyAuthRepository {
  _FakeAgyAuthRepository({
    required this.status,
    this.logoutResult,
  });

  AgyAuthState status;
  AgyAuthState? logoutResult;
  /// Kết quả gửi mã (mặc định: terminal vẫn mở, không lỗi)
  AgyAuthState? submitResult;
  final calls = <String>[];

  /// Kết quả kiểm tra `agy:auth:check` (mặc định: trạng thái hiện tại)
  AgyAuthState? checkResult;

  bool _started = false;

  final _updates = StreamController<AgyAuthState>.broadcast();

  /// Giả lập server đẩy `agy:auth:update`
  void emit(AgyAuthState state) => _updates.add(state);

  Future<void> dispose() => _updates.close();

  @override
  Stream<AgyAuthState> get updates => _updates.stream;

  @override
  Future<AgyAuthState> fetchStatus() async {
    calls.add('status');
    return status;
  }

  AccountsStatus accounts = AccountsStatus.empty;

  @override
  Future<AccountsStatus> fetchAccounts() async => accounts;

  @override
  Future<AgyAuthState> logout() async {
    calls.add('logout');
    return logoutResult ?? _out();
  }

  @override
  Future<AgyAuthState> checkStatus() async {
    calls.add('check');
    // Sau khi bắt đầu đăng nhập, server vẫn báo đang ở terminal đăng nhập (không phải đã đăng xuất)
    if (checkResult == null && _started && !status.terminalOpen) return _terminal();
    return checkResult ?? status;
  }

  @override
  Future<AgyAuthState> startLogin() async {
    calls.add('start');
    _started = true;
    return _terminal();
  }

  @override
  Future<AgyAuthState> submitCode(String code) async {
    calls.add('submit');
    submittedCode = code;
    return submitResult ?? _terminal();
  }

  String? submittedCode;

  @override
  Future<AgyAuthState> cancelLogin() async {
    calls.add('cancel');
    return _out();
  }

}

/// Claude giả: mặc định chưa đăng nhập; [loggedIn] bật trạng thái đã đăng nhập gói pro
class _FakeClaudeRepo implements ClaudeAuthRepository {
  _FakeClaudeRepo({this.loggedIn = false});

  final bool loggedIn;

  @override
  Stream<ClaudeAuthState> get updates => const Stream.empty();

  @override
  Future<ClaudeAuthState> fetchStatus() async => ClaudeAuthState(
        ok: true,
        loggedIn: loggedIn,
        email: loggedIn ? 'claude@example.com' : '',
        subscriptionType: loggedIn ? 'pro' : '',
        loginUrl: '',
        error: '',
      );

  @override
  Future<ClaudeAuthState> logout() async => fetchStatus();

  @override
  Future<ClaudeAuthState> startLogin() async => fetchStatus();

  @override
  Future<ClaudeAuthState> submitCode(String code) async => fetchStatus();

  @override
  Future<ClaudeAuthState> cancelLogin() async => fetchStatus();
}

class _FakeQuotaRepo implements QuotaRepository {
  _FakeQuotaRepo({this.reports = const {}});

  final Map<String, QuotaReport?> reports;
  final calls = <String>[];

  @override
  Future<QuotaSnapshot?> fetchAll(String address) async => null;

  @override
  Future<QuotaReport?> fetchProvider(String address, String provider) async {
    calls.add(provider);
    return reports[provider];
  }
}

QuotaReport _sampleQuota(String provider, String groupName, double pct) {
  return QuotaReport(
    provider: provider,
    groups: [
      ModelQuotaGroup(
        displayName: groupName,
        description: '',
        buckets: [
          ModelQuotaBucket(
            bucketId: '$provider-weekly',
            displayName: 'Weekly',
            description: '',
            window: 'weekly',
            remainingFraction: pct / 100.0,
            remainingPercent: pct,
            resetTime: '2026-12-25T13:00:00Z',
          ),
        ],
      ),
    ],
  );
}

Future<void> _pump(
  WidgetTester tester,
  _FakeAgyAuthRepository repo, {
  bool claudeLoggedIn = false,
  bool codexLoggedIn = false,
  QuotaRepository? quotaRepository,
  // Spinner đang quay không bao giờ "settle": màn có spinner dùng settle: false
  bool settle = true,
}) async {
  addTearDown(repo.dispose);
  await tester.pumpWidget(ProviderScope(child: MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF00897B),
        brightness: Brightness.light,
      ),
      home: AccountsScreen(
        repository: repo,
        claudeRepository: _FakeClaudeRepo(loggedIn: claudeLoggedIn),
        codexRepository: _FakeCodexRepo(loggedIn: codexLoggedIn),
        quotaRepository: quotaRepository ?? _FakeQuotaRepo(),
      ),
    ),));
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
  }
}

void main() {
  testWidgets('chưa đăng nhập: bấm đăng nhập gọi start và hiện terminal đăng nhập', (tester) async {
    final repo = _FakeAgyAuthRepository(status: _out());
    await _pump(tester, repo);

    expect(find.text('Chưa đăng nhập'), findsWidgets);
    await tester.tap(find.text('Đăng nhập bằng Google'));
    await tester.pumpAndSettle();

    expect(repo.calls, containsAllInOrder(['check', 'start']));
    expect(find.text('Hủy đăng nhập'), findsOneWidget);
    // Lúc bắt đầu chỉ có terminal SSH: chưa có link, chưa có ô nhập mã
    expect(find.widgetWithText(TextField, 'Mã xác thực'), findsNothing);
    expect(find.text('Mở link'), findsNothing);
    expect(find.text('Sao chép'), findsNothing);
  });

  testWidgets('có link đăng nhập: hiện đủ link để sao chép', (tester) async {
    const url =
        'https://accounts.google.com/o/oauth2/auth?client_id=abc&access_type=offline&state=xyz';
    final repo = _FakeAgyAuthRepository(status: _terminal(loginUrl: url));
    await _pump(tester, repo);

    // Link đầy đủ nằm nguyên trong một SelectableText (không bị cắt như trong terminal)
    expect(find.byWidgetPredicate((w) => w is SelectableText && w.data == url), findsOneWidget);
    expect(find.text('Sao chép'), findsOneWidget);
    expect(find.text('Mở link'), findsOneWidget);
    // Terminal SSH vẫn hiện suốt quá trình đăng nhập; link và ô mã nằm bên dưới
    expect(find.byType(SshTerminalPanel), findsNothing);
    expect(find.text('Mở terminal (chỉ khi cần)'), findsOneWidget);
  });

  testWidgets('link do server đọc hiện ngay, terminal ẩn đến khi người dùng mở', (tester) async {
    final repo = _FakeAgyAuthRepository(status: _terminal(loginUrl: _link, stage: 'awaiting_token'));
    await _pump(tester, repo);

    expect(find.text('Mở link'), findsOneWidget);
    expect(find.byType(SshTerminalPanel), findsNothing);
    final openTermBtn = find.text('Mở terminal (chỉ khi cần)');
    await tester.ensureVisible(openTermBtn);
    await tester.pumpAndSettle();
    await tester.tap(openTermBtn);
    await tester.pumpAndSettle();
    expect(find.byType(SshTerminalPanel), findsOneWidget);
    // Mở terminal không làm mất link
    expect(find.text('Mở link'), findsOneWidget);
  });

  testWidgets('màn không còn link: ẩn nút mở link, sao chép và ô mã; terminal vẫn hiện', (tester) async {
    final repo = _FakeAgyAuthRepository(status: _terminal(loginUrl: _link, stage: 'awaiting_token'));
    await _pump(tester, repo);
    expect(find.text('Mở link'), findsOneWidget);

    repo.emit(_terminal(stage: 'waiting_link'));
    await tester.pumpAndSettle();

    expect(find.text('Mở link'), findsNothing);
    expect(find.text('Sao chép'), findsNothing);
    expect(find.widgetWithText(TextField, 'Mã xác thực'), findsNothing);
    expect(find.byType(SshTerminalPanel), findsNothing);
    expect(find.text('Mở terminal (chỉ khi cần)'), findsOneWidget);
  });

  testWidgets('đang đăng nhập: không hỏi agy định kỳ; server đẩy agy:auth:update khi vào màn chat thì chuyển đã đăng nhập', (tester) async {
    final repo = _FakeAgyAuthRepository(status: _terminal());
    await _pump(tester, repo);
    final checksBefore = repo.calls.where((c) => c == 'check').length;

    await tester.pump(const Duration(seconds: 10));
    expect(repo.calls.where((c) => c == 'check').length, checksBefore, reason: 'không còn polling agy:auth:check');

    repo.emit(_in());
    await tester.pumpAndSettle();
    expect(find.text('Đã đăng nhập'), findsOneWidget);
  });

  testWidgets('dán mã xác thực rồi gửi: mã được gửi tới server', (tester) async {
    final repo = _FakeAgyAuthRepository(status: _terminal(loginUrl: _link, stage: 'awaiting_token'));
    // Link + ô mã + nút Xác nhận (terminal đã ẩn): viewport đủ cao để thấy nút
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(800, 1200);
    addTearDown(tester.view.resetPhysicalSize);
    await _pump(tester, repo);

    await tester.enterText(find.widgetWithText(TextField, 'Mã xác thực'), '  4/0AbC-xyz  ');
    await tester.tap(find.widgetWithText(FilledButton, 'Xác nhận'));
    await tester.pumpAndSettle();

    expect(repo.calls.contains('submit'), isTrue);
    expect(repo.submittedCode, '4/0AbC-xyz');
  });

  testWidgets('đã gửi mã: terminal SSH vẫn hiện, nút mở link, sao chép, ô mã và Xác nhận vẫn bấm được', (tester) async {
    final repo = _FakeAgyAuthRepository(status: _terminal(loginUrl: _link, stage: 'verifying'));
    await _pump(tester, repo, settle: false);

    expect(find.text('Đang xác nhận mã với agy...'), findsOneWidget);
    expect(find.byType(SshTerminalPanel), findsNothing);
    expect(find.text('Mở terminal (chỉ khi cần)'), findsOneWidget);
    final field = tester.widget<TextField>(find.widgetWithText(TextField, 'Mã xác thực'));
    expect(field.enabled, isNot(false));
    final confirm = tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Xác nhận'));
    expect(confirm.onPressed, isNotNull);
    final open = tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Mở link'));
    expect(open.onPressed, isNotNull);
    final copy = tester.widget<OutlinedButton>(find.widgetWithText(OutlinedButton, 'Sao chép'));
    expect(copy.onPressed, isNotNull);
  });

  testWidgets('mã bị từ chối khi nhập (lỗi nhập): vẫn giữ link và ô mã để nhập lại', (tester) async {
    final repo = _FakeAgyAuthRepository(status: _terminal(loginUrl: _link, stage: 'awaiting_token'))
      ..submitResult = const AgyAuthState(
        ok: false,
        loggedIn: false,
        error: 'Mã xác thực không được chứa khoảng trắng hoặc ký tự điều khoản.',
        phase: 'login_terminal',
        sshSessionId: _sid,
        sshHostId: 6,
        loginUrl: _link,
        loginStage: 'awaiting_token',
      );
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(800, 1200);
    addTearDown(tester.view.resetPhysicalSize);
    await _pump(tester, repo);

    await tester.enterText(find.widgetWithText(TextField, 'Mã xác thực'), 'abc');
    await tester.tap(find.widgetWithText(FilledButton, 'Xác nhận'));
    await tester.pumpAndSettle();

    expect(find.text('Mã xác thực không được chứa khoảng trắng hoặc ký tự điều khoản.'), findsOneWidget);
    expect(find.widgetWithText(TextField, 'Mã xác thực'), findsOneWidget);
    expect(find.text('Sao chép'), findsOneWidget);
  });

  testWidgets('agy báo lỗi sau khi xác nhận: quay về nút Google, không còn terminal', (tester) async {
    final repo = _FakeAgyAuthRepository(status: _terminal(loginUrl: _link, stage: 'verifying'));
    await _pump(tester, repo, settle: false);

    repo.emit(const AgyAuthState(
      ok: false,
      loggedIn: false,
      error: 'Xác thực thất bại: Malformed auth code. Bấm Đăng nhập bằng Google để thử lại.',
      phase: 'failed',
    ));
    await tester.pumpAndSettle();

    expect(find.textContaining('Xác thực thất bại: Malformed auth code'), findsOneWidget);
    expect(find.text('Đăng nhập bằng Google'), findsOneWidget);
    expect(find.byType(SshTerminalPanel), findsNothing);
    expect(find.text('Hủy đăng nhập'), findsNothing);
  });

  testWidgets('agy chờ điều khoản sau khi nhận mã: hướng dẫn xác nhận trong terminal', (tester) async {
    // Sang bước điều khoản thì link đã không còn trên màn hình
    final repo = _FakeAgyAuthRepository(status: _terminal(stage: 'awaiting_terms'));
    await _pump(tester, repo);

    expect(find.textContaining('chờ bạn xác nhận điều khoản trong terminal'), findsOneWidget);
    expect(find.byType(SshTerminalPanel), findsOneWidget);
    expect(find.widgetWithText(TextField, 'Mã xác thực'), findsNothing);
  });

  testWidgets('hủy đăng nhập đang chờ: gọi cancel và đưa về nút đăng nhập', (tester) async {
    final repo = _FakeAgyAuthRepository(status: _terminal());
    await _pump(tester, repo);

    // Nút nằm dưới khung terminal (cao 360): viewport đủ cao để bấm được không cần cuộn
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(800, 1000);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hủy đăng nhập'));
    await tester.pumpAndSettle();

    expect(repo.calls.contains('cancel'), isTrue);
    expect(find.text('Đăng nhập bằng Google'), findsOneWidget);
    expect(find.text('Hủy đăng nhập'), findsNothing);
  });

  testWidgets('agy thoát khi chưa đăng nhập: server báo lỗi, không còn terminal', (tester) async {
    final repo = _FakeAgyAuthRepository(status: _terminal());
    await _pump(tester, repo);

    repo.emit(const AgyAuthState(
      ok: false,
      loggedIn: false,
      error: _exitedError,
      phase: 'failed',
    ));
    await tester.pumpAndSettle();

    expect(find.text(_exitedError), findsOneWidget);
    expect(find.text('Đăng nhập bằng Google'), findsOneWidget);
    expect(find.text('Hủy đăng nhập'), findsNothing);
    expect(find.text('Đã đăng nhập'), findsNothing);
  });

  testWidgets('đăng nhập xong trong terminal: server đẩy event, chuyển sang đã đăng nhập', (tester) async {
    final repo = _FakeAgyAuthRepository(status: _terminal());
    await _pump(tester, repo);

    repo.emit(_in());
    await tester.pumpAndSettle();

    expect(find.text('Đã đăng nhập'), findsOneWidget);
    expect(find.text('Đăng xuất'), findsOneWidget);
    expect(find.text('Đã đăng nhập agy'), findsOneWidget);
    expect(find.text('Hủy đăng nhập'), findsNothing);
  });

  testWidgets('đã đăng nhập: đăng xuất phải qua hộp xác nhận', (tester) async {
    final repo = _FakeAgyAuthRepository(status: _in());
    await _pump(tester, repo);

    expect(find.text('Đã đăng nhập'), findsOneWidget);
    await tester.tap(find.text('Đăng xuất'));
    await tester.pumpAndSettle();

    // Chưa xác nhận thì chưa gọi logout
    expect(find.text('Đăng xuất agy?'), findsOneWidget);
    expect(repo.calls.contains('logout'), isFalse);

    await tester.tap(find.widgetWithText(FilledButton, 'Đăng xuất'));
    await tester.pumpAndSettle();

    expect(repo.calls.contains('logout'), isTrue);
    expect(find.text('Chưa đăng nhập'), findsWidgets);
    expect(find.text('Đăng nhập bằng Google'), findsOneWidget);
  });

  testWidgets('đăng xuất thất bại: vẫn giữ trạng thái đã đăng nhập', (tester) async {
    final repo = _FakeAgyAuthRepository(
      status: _in(),
      logoutResult: const AgyAuthState(
        ok: false,
        loggedIn: true,
        error: 'Agy vẫn báo đang đăng nhập sau khi đăng xuất',
      ),
    );
    await _pump(tester, repo);

    await tester.tap(find.text('Đăng xuất'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Đăng xuất'));
    await tester.pumpAndSettle();

    expect(find.text('Đã đăng nhập'), findsOneWidget);
    expect(find.text('Agy vẫn báo đang đăng nhập sau khi đăng xuất'), findsOneWidget);
  });

  testWidgets('tài khoản: hiện email và gói agy, và trạng thái Claude Code CLI', (tester) async {
    final repo = _FakeAgyAuthRepository(status: _in());
    repo.accounts = const AccountsStatus(
      agyLoggedIn: true,
      agyEmail: 'a@example.com',
      agyPlan: 'Pro',
      claudeLoggedIn: true,
      claudePlan: 'pro',
    );
    await _pump(tester, repo, claudeLoggedIn: true);

    expect(find.text('Tài khoản'), findsOneWidget);
    expect(find.text('Antigravity (agy)'), findsOneWidget);
    expect(find.text('Claude Code CLI'), findsOneWidget);
    // Thẻ agy và thẻ Claude dùng chung một widget: email nằm riêng, gói hiện thành nhãn PRO
    expect(find.text('a@example.com'), findsOneWidget);
    expect(find.text('PRO'), findsNWidgets(2));
  });

  testWidgets('chưa đăng nhập thì không hiện quota và không gọi API quota', (
    tester,
  ) async {
    final repo = _FakeAgyAuthRepository(status: _out());
    final quotaRepo = _FakeQuotaRepo(
      reports: {
        kQuotaProviderAgy: _sampleQuota(kQuotaProviderAgy, 'Gemini Models', 54),
        kQuotaProviderClaude: _sampleQuota(
          kQuotaProviderClaude,
          'Claude Code CLI',
          65,
        ),
      },
    );
    await _pump(
      tester,
      repo,
      claudeLoggedIn: false,
      quotaRepository: quotaRepo,
    );

    expect(find.text('Quota tài khoản'), findsNothing);
    expect(find.text('Gemini Models'), findsNothing);
    expect(find.text('Claude Code CLI (pro)'), findsNothing);
    expect(quotaRepo.calls, isEmpty);
  });

  testWidgets(
    'đã đăng nhập hiện quota bên trong card của từng tài khoản; đăng xuất thì ẩn ngay',
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(900, 1200);
      addTearDown(tester.view.resetPhysicalSize);

      final repo = _FakeAgyAuthRepository(status: _in());
      final quotaRepo = _FakeQuotaRepo(
        reports: {
          kQuotaProviderAgy: _sampleQuota(
            kQuotaProviderAgy,
            'Gemini Models (Pro)',
            54,
          ),
          kQuotaProviderClaude: _sampleQuota(
            kQuotaProviderClaude,
            'Claude Code CLI (pro)',
            65,
          ),
        },
      );
      await _pump(
        tester,
        repo,
        claudeLoggedIn: true,
        quotaRepository: quotaRepo,
      );

      expect(find.text('Quota tài khoản'), findsNWidgets(2));
      expect(find.text('Gemini Models (Pro)'), findsOneWidget);
      expect(find.text('54%'), findsOneWidget);
      expect(find.text('Claude Code CLI (pro)'), findsOneWidget);
      expect(find.text('65%'), findsOneWidget);
      expect(quotaRepo.calls, containsAll([kQuotaProviderAgy, kQuotaProviderClaude]));

      // Đăng xuất agy: quota trong thẻ agy phải ẩn đi ngay, chỉ còn thẻ Claude
      await tester.tap(find.text('Đăng xuất').first);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Đăng xuất'));
      await tester.pumpAndSettle();

      expect(find.text('Gemini Models (Pro)'), findsNothing);
      expect(find.text('54%'), findsNothing);
      expect(find.text('Quota tài khoản'), findsOneWidget);
      expect(find.text('Claude Code CLI (pro)'), findsOneWidget);
    },
  );

  testWidgets('bấm làm mới quota hiện Đang tải ngay và cập nhật khi server trả về', (
    tester,
  ) async {
    final repo = _FakeAgyAuthRepository(status: _in());
    final pending = Completer<QuotaReport?>();
    var count = 0;
    final quotaRepo = _CallbackQuotaRepo((provider) {
      if (provider != kQuotaProviderAgy) return Future.value(null);
      count++;
      if (count == 1) {
        return Future.value(_sampleQuota(kQuotaProviderAgy, 'Gemini Models', 50));
      }
      return pending.future;
    });
    await _pump(
      tester,
      repo,
      claudeLoggedIn: false,
      quotaRepository: quotaRepo,
    );

    expect(find.text('50%'), findsOneWidget);
    await tester.tap(find.byKey(const Key('refresh-quota-agy')));
    await tester.pump();
    // Phản hồi ngay trước khi server trả lời
    expect(find.text('Đang tải…'), findsOneWidget);

    pending.complete(_sampleQuota(kQuotaProviderAgy, 'Gemini Models', 42));
    await tester.pumpAndSettle();
    expect(find.text('Đang tải…'), findsNothing);
    expect(find.text('42%'), findsOneWidget);
  });

  testWidgets('desktop hiển thị 3 tài khoản (agy, Claude, Codex) dạng lưới 3 cột ngang hàng', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final repo = _FakeAgyAuthRepository(status: _in());
    await _pump(tester, repo, claudeLoggedIn: true, codexLoggedIn: true);

    expect(find.byKey(const Key('accounts-desktop-grid')), findsOneWidget);
    expect(find.byKey(const Key('accounts-mobile-list')), findsNothing);
    expect(find.text('Antigravity (agy)'), findsOneWidget);
    expect(find.text('Claude Code CLI'), findsOneWidget);
    expect(find.text('OpenAI Codex'), findsOneWidget);

    final agyPos = tester.getTopLeft(find.byKey(const Key('account-card-agy')));
    final claudePos = tester.getTopLeft(find.byKey(const Key('account-card-claude')));
    final codexPos = tester.getTopLeft(find.byKey(const Key('account-card-codex')));
    // 3 cột cùng hàng ngang (cùng y), từ trái sang phải
    expect(agyPos.dy, claudePos.dy);
    expect(claudePos.dy, codexPos.dy);
    expect(agyPos.dx, lessThan(claudePos.dx));
    expect(claudePos.dx, lessThan(codexPos.dx));
  });

  testWidgets('mobile hiển thị 3 tài khoản xếp dọc', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final repo = _FakeAgyAuthRepository(status: _in());
    await _pump(tester, repo, claudeLoggedIn: true);

    expect(find.byKey(const Key('accounts-mobile-list')), findsOneWidget);
    expect(find.byKey(const Key('accounts-desktop-grid')), findsNothing);
    expect(find.text('Antigravity (agy)'), findsOneWidget);
    expect(find.text('Claude Code CLI'), findsOneWidget);
    expect(find.text('OpenAI Codex'), findsOneWidget);
  });
}

class _FakeCodexRepo implements CodexAuthRepository {
  _FakeCodexRepo({this.loggedIn = false});

  final bool loggedIn;

  @override
  Stream<CodexAuthState> get updates => const Stream.empty();

  @override
  Future<CodexAuthState?> fetchStatusRest(String serverAddress) async =>
      CodexAuthState(
        ok: true,
        loggedIn: loggedIn,
        email: loggedIn ? 'codex@example.com' : '',
        planType: loggedIn ? 'plus' : '',
        loginUrl: '',
        error: '',
        phase: loggedIn ? 'logged_in' : 'logged_out',
      );

  @override
  Future<CodexAuthState> fetchStatus() async => CodexAuthState(
    ok: true,
    loggedIn: loggedIn,
    loginUrl: '',
    error: '',
    phase: loggedIn ? 'logged_in' : 'logged_out',
  );

  @override
  Future<CodexAuthState> startLogin() async => const CodexAuthState(
    ok: true,
    loggedIn: false,
    loginUrl: '',
    error: '',
  );

  @override
  Future<CodexAuthState> cancelLogin() async => const CodexAuthState(
    ok: true,
    loggedIn: false,
    loginUrl: '',
    error: '',
  );

  @override
  Future<CodexAuthState> logout() async => const CodexAuthState(
    ok: true,
    loggedIn: false,
    loginUrl: '',
    error: '',
    phase: 'logged_out',
  );
}

class _CallbackQuotaRepo implements QuotaRepository {
  _CallbackQuotaRepo(this._onFetch);

  final Future<QuotaReport?> Function(String provider) _onFetch;

  @override
  Future<QuotaSnapshot?> fetchAll(String address) async => null;

  @override
  Future<QuotaReport?> fetchProvider(String address, String provider) =>
      _onFetch(provider);
}
