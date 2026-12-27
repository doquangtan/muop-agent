import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_auth_entities.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_sandbox_entities.dart';
import 'package:muop_agent/features/chat/presentation/agy_account_picker.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';

const _server = '127.0.0.1:8787';

class _FakeSandboxRepo implements AgySandboxRepository {
  _FakeSandboxRepo({
    this.availability = const AgySandboxAvailability(
      supported: true,
      bwrapPath: '/usr/bin/bwrap',
    ),
    List<AgySandboxAccount>? initialAccounts,
  }) : accounts = List<AgySandboxAccount>.of(initialAccounts ?? const []);

  AgySandboxAvailability availability;
  List<AgySandboxAccount> accounts;
  int availabilityCalls = 0;
  int listCalls = 0;

  Future<AgySandboxResult<AgySandboxAvailability>> Function()? onAvailability;
  Future<AgySandboxResult<List<AgySandboxAccount>>> Function()? onList;

  final _authUpdates = StreamController<AgySandboxAuthUpdate>.broadcast();
  final _reconnects = StreamController<void>.broadcast();

  void emitAuthUpdate(String accountId, {required bool loggedIn}) {
    _authUpdates.add(
      AgySandboxAuthUpdate(
        accountId: accountId,
        state: AgyAuthState(
          ok: true,
          loggedIn: loggedIn,
          error: '',
          phase: loggedIn ? 'logged_in' : 'logged_out',
        ),
      ),
    );
  }

  void emitReconnect() => _reconnects.add(null);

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
    availabilityCalls++;
    if (onAvailability != null) return onAvailability!();
    return AgySandboxResult.success(availability);
  }

  @override
  Future<AgySandboxResult<List<AgySandboxAccount>>> listAccounts(
    String serverAddress,
  ) async {
    listCalls++;
    if (onList != null) return onList!();
    return AgySandboxResult.success(List<AgySandboxAccount>.of(accounts));
  }

  @override
  Future<AgySandboxResult<AgySandboxAccount>> createAccount(
    String serverAddress,
    String label,
  ) => throw UnimplementedError();

  @override
  Future<AgySandboxResult<AgySandboxAccount>> renameAccount(
    String serverAddress,
    String accountId,
    String label,
  ) => throw UnimplementedError();

  @override
  Future<AgySandboxResult<void>> deleteAccount(
    String serverAddress,
    String accountId,
  ) => throw UnimplementedError();

  @override
  Future<AgyAuthState> fetchAuthStatus(
    String serverAddress,
    String accountId,
  ) => throw UnimplementedError();

  @override
  Future<AgyAuthState> startLogin(String serverAddress, String accountId) =>
      throw UnimplementedError();

  @override
  Future<AgyAuthState> submitCode(
    String serverAddress,
    String accountId,
    String code,
  ) => throw UnimplementedError();

  @override
  Future<AgyAuthState> cancelLogin(String serverAddress, String accountId) =>
      throw UnimplementedError();

  @override
  Future<AgyAuthState> logout(String serverAddress, String accountId) =>
      throw UnimplementedError();

  @override
  Future<QuotaReport?> fetchQuota(String serverAddress, String accountId) =>
      throw UnimplementedError();
}

class _FakeConversationAccountStore implements ConversationAgyAccountStore {
  _FakeConversationAccountStore({this.currentAccountId});

  String? currentAccountId;
  final calls = <String>[];

  Future<AgySandboxResult<String?>> Function(String conversationId)? onFetch;
  Future<AgySandboxResult<String?>> Function(
    String conversationId,
    String? accountId,
  )? onSet;

  @override
  Future<AgySandboxResult<String?>> fetchAccount(
    String serverAddress,
    String conversationId,
  ) async {
    calls.add('get:$conversationId');
    if (onFetch != null) return onFetch!(conversationId);
    return AgySandboxResult.success(currentAccountId);
  }

  @override
  Future<AgySandboxResult<String?>> setAccount(
    String serverAddress,
    String conversationId,
    String? accountId,
  ) async {
    calls.add('put:$conversationId:${accountId ?? ''}');
    if (onSet != null) return onSet!(conversationId, accountId);
    currentAccountId = (accountId == null || accountId.trim().isEmpty)
        ? null
        : accountId.trim();
    return AgySandboxResult.success(currentAccountId);
  }
}

Widget _wrap(
  Widget child, {
  Brightness brightness = Brightness.dark,
  bool disableAnimations = false,
  double width = 420,
}) {
  return MaterialApp(
    theme: buildAppTheme(seedColor: kDefaultThemeSeed, brightness: brightness),
    home: MediaQuery(
      data: MediaQueryData(
        size: Size(width, 800),
        disableAnimations: disableAnimations,
      ),
      child: Scaffold(
        body: Padding(
          padding: const EdgeInsets.all(16),
          child: SizedBox(width: width - 32, child: child),
        ),
      ),
    ),
  );
}

List<AgySandboxAccount> _sampleAccounts() => const [
  AgySandboxAccount(
    id: 'sb-work',
    label: 'Công việc',
    email: 'work@example.com',
    plan: 'pro',
    loggedIn: true,
    hubRunning: true,
    enabled: true,
  ),
  AgySandboxAccount(
    id: 'sb-unlogged',
    label: 'Tài khoản phụ',
    loggedIn: false,
    enabled: true,
  ),
  AgySandboxAccount(
    id: 'sb-disabled',
    label: 'Đã khóa',
    email: 'off@example.com',
    loggedIn: true,
    enabled: false,
  ),
];

void main() {
  group('Helper contract T6', () {
    test('isAgyChatModel chỉ khớp model agy:*', () {
      expect(isAgyChatModel('agy:gemini-3-pro'), isTrue);
      expect(isAgyChatModel('claude-cli:sonnet-5.5'), isFalse);
      expect(isAgyChatModel('codex:gpt-5-medium'), isFalse);
      expect(isAgyChatModel('peer:node1/agy:gemini'), isFalse);
    });

    test('applyAgyAccountField gắn id sandbox và gỡ khi null/rỗng', () {
      final p1 = applyAgyAccountField({'prompt': 'hi'}, '  sb-work  ');
      expect(p1['agyAccountId'], 'sb-work');

      final p2 = applyAgyAccountField(p1, null);
      expect(p2.containsKey('agyAccountId'), isFalse);

      final p3 = applyAgyAccountField({'agyAccountId': 'sb-old'}, '   ');
      expect(p3.containsKey('agyAccountId'), isFalse);
    });
  });

  group('AgyAccountPicker', () {
    testWidgets('hiển thị trạng thái đang tải với ThrottledSpinner', (
      tester,
    ) async {
      final repo = _FakeSandboxRepo();
      final completer = Completer<AgySandboxResult<AgySandboxAvailability>>();
      repo.onAvailability = () => completer.future;

      await tester.pumpWidget(
        _wrap(AgyAccountPicker(serverAddress: _server, repository: repo)),
      );
      await tester.pump();

      expect(find.byKey(const Key('agy-account-loading')), findsOneWidget);
      expect(find.text('Đang tải tài khoản agy…'), findsOneWidget);
      expect(find.byType(ThrottledSpinner), findsOneWidget);

      completer.complete(
        AgySandboxResult.success(
          const AgySandboxAvailability(
            supported: true,
            bwrapPath: '/usr/bin/bwrap',
          ),
        ),
      );
      await tester.pumpAndSettle();
      await repo.dispose();
    });

    testWidgets(
      'chọn tài khoản trước lượt đầu trên hội thoại mới và chặn tài khoản chưa đăng nhập/bị tắt',
      (tester) async {
        final repo = _FakeSandboxRepo(initialAccounts: _sampleAccounts());
        final store = _FakeConversationAccountStore();
        final changes = <String?>[];

        await tester.pumpWidget(
          _wrap(
            AgyAccountPicker(
              serverAddress: _server,
              repository: repo,
              accountStore: store,
              onChanged: changes.add,
              mainAccountEmail: 'main@example.com',
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Tài khoản agy: Tài khoản chính'), findsOneWidget);

        await tester.tap(find.byKey(const Key('agy-account-selector')));
        await tester.pumpAndSettle();

        // Tài khoản chưa đăng nhập và bị tắt phải mờ kèm lý do rõ ràng.
        final unloggedFinder = find.byKey(
          const Key('agy-account-option-sb-unlogged'),
        );
        final unloggedReasonFinder = find.byKey(
          const Key('agy-account-option-disabled-reason-sb-unlogged'),
        );
        expect(unloggedFinder, findsOneWidget);
        expect(unloggedReasonFinder, findsOneWidget);
        expect(
          find.text('Chưa đăng nhập — đăng nhập ở màn Tài khoản'),
          findsOneWidget,
        );
        final unloggedOpacity = tester.widget<Opacity>(
          find
              .descendant(of: unloggedFinder, matching: find.byType(Opacity))
              .first,
        );
        expect(unloggedOpacity.opacity, lessThan(1.0));

        final disabledFinder = find.byKey(
          const Key('agy-account-option-sb-disabled'),
        );
        expect(disabledFinder, findsOneWidget);
        expect(find.text('Đang bị tắt — không thể chọn'), findsOneWidget);
        final disabledItem = tester.widget<PopupMenuItem<String>>(
          disabledFinder,
        );
        expect(disabledItem.enabled, isFalse);

        // Thử bấm vào tài khoản chưa đăng nhập — không được chọn.
        await tester.tap(unloggedFinder);
        await tester.pumpAndSettle();
        expect(changes, isEmpty);
        expect(find.text('Tài khoản agy: Tài khoản chính'), findsOneWidget);

        // Chọn tài khoản sandbox đã đăng nhập.
        await tester.tap(find.byKey(const Key('agy-account-option-sb-work')));
        await tester.pumpAndSettle();

        expect(changes, ['sb-work']);
        expect(store.calls, isEmpty); // Chưa có conversationId nên chưa gọi PUT.
        expect(find.text('Tài khoản agy: Công việc'), findsOneWidget);

        // Đổi lại về Tài khoản chính.
        await tester.tap(find.byKey(const Key('agy-account-selector')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('agy-account-option-main')));
        await tester.pumpAndSettle();

        expect(changes, ['sb-work', null]);
        expect(find.text('Tài khoản agy: Tài khoản chính'), findsOneWidget);
        await repo.dispose();
      },
    );

    testWidgets(
      'đổi tài khoản khi đã có conversationId: hiện bận ngay, chờ server xác nhận và đối soát GET',
      (tester) async {
        final repo = _FakeSandboxRepo(initialAccounts: _sampleAccounts());
        final store = _FakeConversationAccountStore(currentAccountId: null);
        final putCompleter = Completer<AgySandboxResult<String?>>();
        store.onSet = (cid, accId) => putCompleter.future;

        final changes = <String?>[];

        await tester.pumpWidget(
          _wrap(
            AgyAccountPicker(
              serverAddress: _server,
              conversationId: 'conv-1',
              repository: repo,
              accountStore: store,
              onChanged: changes.add,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(store.calls, ['get:conv-1']);

        await tester.tap(find.byKey(const Key('agy-account-selector')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('agy-account-option-sb-work')));
        await tester.pump();

        // Ngay sau khi bấm: hiển thị trạng thái bận, chưa đổi lạc quan.
        expect(find.byKey(const Key('agy-account-saving')), findsOneWidget);
        expect(find.text('Đang đổi tài khoản…'), findsOneWidget);
        expect(changes, isEmpty);

        // Chờ hết animation chuyển trạng thái trong khi PUT vẫn chưa trả về.
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.byKey(const Key('agy-account-selector')), findsNothing);
        expect(find.byKey(const Key('agy-account-saving')), findsOneWidget);

        // Server xác nhận PUT rồi đối soát GET.
        store.currentAccountId = 'sb-work';
        putCompleter.complete(AgySandboxResult.success('sb-work'));
        await tester.pumpAndSettle();

        expect(store.calls, ['get:conv-1', 'put:conv-1:sb-work', 'get:conv-1']);
        expect(changes, ['sb-work']);
        expect(find.text('Tài khoản agy: Công việc'), findsOneWidget);
        await repo.dispose();
      },
    );

    testWidgets(
      'lỗi PUT không kẹt trạng thái bận, hiện banner lỗi tiếng Việt và đối soát trạng thái thật',
      (tester) async {
        final repo = _FakeSandboxRepo(initialAccounts: _sampleAccounts());
        final store = _FakeConversationAccountStore(currentAccountId: null);
        store.onSet = (cid, accId) async => AgySandboxResult.failure(
          'Conversation đang có lượt chạy, hãy chờ xong hoặc dừng lượt rồi đổi tài khoản',
        );

        final changes = <String?>[];

        await tester.pumpWidget(
          _wrap(
            AgyAccountPicker(
              serverAddress: _server,
              conversationId: 'conv-2',
              repository: repo,
              accountStore: store,
              onChanged: changes.add,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('agy-account-selector')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('agy-account-option-sb-work')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('agy-account-saving')), findsNothing);
        expect(
          find.byKey(const Key('agy-account-action-error')),
          findsOneWidget,
        );
        expect(
          find.textContaining('Conversation đang có lượt chạy'),
          findsOneWidget,
        );
        expect(store.calls, ['get:conv-2', 'put:conv-2:sb-work', 'get:conv-2']);
        expect(changes, isEmpty);
        expect(find.text('Tài khoản agy: Tài khoản chính'), findsOneWidget);
        await repo.dispose();
      },
    );

    testWidgets(
      'sau lượt đầu khóa lại chỉ hiển thị nhãn kèm banner giải thích',
      (tester) async {
        final repo = _FakeSandboxRepo(initialAccounts: _sampleAccounts());
        final store = _FakeConversationAccountStore(
          currentAccountId: 'sb-work',
        );

        await tester.pumpWidget(
          _wrap(
            AgyAccountPicker(
              serverAddress: _server,
              conversationId: 'conv-locked',
              hasTurns: true,
              repository: repo,
              accountStore: store,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('agy-account-selector')), findsNothing);
        expect(find.byKey(const Key('agy-account-locked')), findsOneWidget);
        expect(find.text('Tài khoản agy: Công việc'), findsOneWidget);
        expect(
          find.byKey(const Key('agy-account-locked-banner')),
          findsOneWidget,
        );
        expect(find.text(kAgyAccountLockedReason), findsOneWidget);

        await tester.tap(find.byKey(const Key('agy-account-locked')));
        await tester.pumpAndSettle();
        expect(store.calls, ['get:conv-locked']);
        await repo.dispose();
      },
    );

    testWidgets(
      'khóa sau lượt đầu vẫn hiện nhãn và lý do ngay cả khi tải danh sách lỗi',
      (tester) async {
        final repo = _FakeSandboxRepo();
        repo.onAvailability = () async =>
            AgySandboxResult.failure('Mất kết nối máy chủ');
        final store = _FakeConversationAccountStore(
          currentAccountId: 'sb-work',
        );

        await tester.pumpWidget(
          _wrap(
            AgyAccountPicker(
              serverAddress: _server,
              conversationId: 'conv-err-locked',
              hasTurns: true,
              repository: repo,
              accountStore: store,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('agy-account-locked')), findsOneWidget);
        expect(find.text('Tài khoản agy: sb-work'), findsOneWidget);
        expect(
          find.byKey(const Key('agy-account-locked-banner')),
          findsOneWidget,
        );
        await repo.dispose();
      },
    );

    testWidgets('tạm khóa khi đang có lượt chạy và hiện banner lý do', (
      tester,
    ) async {
      final repo = _FakeSandboxRepo(initialAccounts: _sampleAccounts());
      await tester.pumpWidget(
        _wrap(
          AgyAccountPicker(
            serverAddress: _server,
            turnRunning: true,
            repository: repo,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('agy-account-selector')), findsNothing);
      expect(find.byKey(const Key('agy-account-locked')), findsOneWidget);
      expect(
        find.byKey(const Key('agy-account-turn-running-banner')),
        findsOneWidget,
      );
      expect(find.text(kAgyAccountTurnRunningReason), findsOneWidget);
      await repo.dispose();
    });

    testWidgets('lỗi tải danh sách hiện thông báo tiếng Việt và nút Thử lại', (
      tester,
    ) async {
      var fail = true;
      final repo = _FakeSandboxRepo(initialAccounts: _sampleAccounts());
      repo.onList = () async {
        if (fail) return AgySandboxResult.failure('Lỗi đọc DB sandbox');
        return AgySandboxResult.success(_sampleAccounts());
      };

      await tester.pumpWidget(
        _wrap(AgyAccountPicker(serverAddress: _server, repository: repo)),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('agy-account-error')), findsOneWidget);
      expect(find.text('Lỗi đọc DB sandbox'), findsOneWidget);
      expect(find.byKey(const Key('agy-account-retry')), findsOneWidget);

      fail = false;
      await tester.tap(find.byKey(const Key('agy-account-retry')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('agy-account-error')), findsNothing);
      expect(find.byKey(const Key('agy-account-selector')), findsOneWidget);
      await repo.dispose();
    });

    testWidgets('máy chủ chưa hỗ trợ bwrap chỉ hiển thị Tài khoản chính', (
      tester,
    ) async {
      final repo = _FakeSandboxRepo(
        availability: const AgySandboxAvailability(
          supported: false,
          reason: 'Không tìm thấy bwrap',
        ),
      );

      await tester.pumpWidget(
        _wrap(AgyAccountPicker(serverAddress: _server, repository: repo)),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('agy-account-unavailable-note')),
        findsOneWidget,
      );
      expect(
        find.text('Tài khoản agy: Tài khoản chính (Chỉ dùng Tài khoản chính)'),
        findsOneWidget,
      );
      await repo.dispose();
    });

    testWidgets(
      'cập nhật trạng thái đăng nhập qua authUpdates cho phép chọn tài khoản vừa đăng nhập',
      (tester) async {
        final repo = _FakeSandboxRepo(
          initialAccounts: const [
            AgySandboxAccount(
              id: 'sb-new',
              label: 'Tài khoản mới',
              loggedIn: false,
              enabled: true,
            ),
          ],
        );

        await tester.pumpWidget(
          _wrap(AgyAccountPicker(serverAddress: _server, repository: repo)),
        );
        await tester.pumpAndSettle();

        // Cập nhật phía repo rồi phát sự kiện socket.
        repo.accounts = const [
          AgySandboxAccount(
            id: 'sb-new',
            label: 'Tài khoản mới',
            email: 'new@example.com',
            loggedIn: true,
            enabled: true,
          ),
        ];
        repo.emitAuthUpdate('sb-new', loggedIn: true);
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('agy-account-selector')));
        await tester.pumpAndSettle();

        final item = tester.widget<PopupMenuItem<String>>(
          find.byKey(const Key('agy-account-option-sb-new')),
        );
        expect(item.enabled, isTrue);
        await repo.dispose();
      },
    );

    testWidgets('tôn trọng reduceMotionOf khi chuyển trạng thái', (
      tester,
    ) async {
      final repo = _FakeSandboxRepo(initialAccounts: _sampleAccounts());

      await tester.pumpWidget(
        _wrap(
          AgyAccountPicker(serverAddress: _server, repository: repo),
          disableAnimations: true,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(AnimatedSwitcher), findsNothing);
      expect(find.byType(AnimatedSize), findsNothing);
      expect(find.byKey(const Key('agy-account-selector')), findsOneWidget);
      await repo.dispose();
    });

    testWidgets('không overflow trên màn hình mobile hẹp (320px)', (
      tester,
    ) async {
      final repo = _FakeSandboxRepo(initialAccounts: _sampleAccounts());

      await tester.pumpWidget(
        _wrap(
          AgyAccountPicker(
            serverAddress: _server,
            selectedAccountId: 'sb-work',
            repository: repo,
          ),
          width: 320,
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      await repo.dispose();
    });
  });
}
