import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_auth_entities.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_sandbox_entities.dart';
import 'package:muop_agent/features/chat/presentation/agy_account_picker.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/chat/presentation/permission_mode_chip.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/settings/domain/permission_mode_repository.dart';

class _FakePermissionRepo implements AccountAwarePermissionModeRepository {
  _FakePermissionRepo({this.fullAccess = false, this.fetchError});

  bool fullAccess;
  String? fetchError;
  final fetchCalls =
      <({String provider, String? accountId, String? conversationId})>[];
  final saveCalls =
      <
        ({
          String provider,
          bool fullAccess,
          String? accountId,
          String? conversationId,
        })
      >[];

  @override
  Future<PermissionModeState?> fetch({
    required String address,
    required String provider,
  }) async {
    final res = await fetchForAccount(address: address, provider: provider);
    return res.state;
  }

  @override
  Future<String?> save({
    required String address,
    required String provider,
    required bool fullAccess,
  }) => saveForAccount(
    address: address,
    provider: provider,
    fullAccess: fullAccess,
  );

  @override
  Future<PermissionModeFetchResult> fetchForAccount({
    required String address,
    required String provider,
    String? accountId,
    String? conversationId,
  }) async {
    fetchCalls.add((
      provider: provider,
      accountId: accountId,
      conversationId: conversationId,
    ));
    if (fetchError != null) {
      return PermissionModeFetchResult(error: fetchError);
    }
    return PermissionModeFetchResult(
      state: PermissionModeState(fullAccess: fullAccess, editable: true),
      accountId: accountId ?? 'main',
    );
  }

  @override
  Future<String?> saveForAccount({
    required String address,
    required String provider,
    required bool fullAccess,
    String? accountId,
    String? conversationId,
  }) async {
    saveCalls.add((
      provider: provider,
      fullAccess: fullAccess,
      accountId: accountId,
      conversationId: conversationId,
    ));
    this.fullAccess = fullAccess;
    return null;
  }
}

class _FakeSandboxRepo implements AgySandboxRepository {
  _FakeSandboxRepo({this.quotaHandler});

  Future<QuotaReport?> Function(String serverAddress, String accountId)?
  quotaHandler;
  final quotaCalls = <({String serverAddress, String accountId})>[];

  @override
  Stream<AgySandboxAuthUpdate> get authUpdates => const Stream.empty();

  @override
  Stream<void> get reconnectEvents => const Stream.empty();

  @override
  Future<AgySandboxResult<AgySandboxAvailability>> fetchAvailability(
    String serverAddress,
  ) async => AgySandboxResult.success(
    const AgySandboxAvailability(supported: true, bwrapPath: '/usr/bin/bwrap'),
  );

  @override
  Future<AgySandboxResult<List<AgySandboxAccount>>> listAccounts(
    String serverAddress,
  ) async => AgySandboxResult.success(const [
    AgySandboxAccount(
      id: 'sb-dev',
      label: 'Dev',
      loggedIn: true,
      enabled: true,
    ),
  ]);

  @override
  Future<QuotaReport?> fetchQuota(
    String serverAddress,
    String accountId,
  ) async {
    quotaCalls.add((serverAddress: serverAddress, accountId: accountId));
    if (quotaHandler != null) {
      return quotaHandler!(serverAddress, accountId);
    }
    return null;
  }

  @override
  Future<AgySandboxResult<AgySandboxAccount>> createAccount(
    String serverAddress,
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
  Future<AgySandboxResult<AgySandboxAccount>> renameAccount(
    String serverAddress,
    String accountId,
    String label,
  ) => throw UnimplementedError();
}

class _FakeAccountStore implements ConversationAgyAccountStore {
  _FakeAccountStore({this.linkedAccountId});

  String? linkedAccountId;

  @override
  Future<AgySandboxResult<String?>> fetchAccount(
    String serverAddress,
    String conversationId,
  ) async => AgySandboxResult.success(linkedAccountId);

  @override
  Future<AgySandboxResult<String?>> setAccount(
    String serverAddress,
    String conversationId,
    String? accountId,
  ) async {
    linkedAccountId = accountId;
    return AgySandboxResult.success(accountId);
  }
}

QuotaReport _agyReport({required int weekly, required int fiveHour}) =>
    QuotaReport.fromJson(kQuotaProviderAgy, {
      'groups': [
        {
          'displayName': 'Gemini Models',
          'buckets': [
            {'window': '5h', 'remainingPercent': fiveHour},
            {'window': 'weekly', 'remainingPercent': weekly},
          ],
        },
      ],
    });

ConversationSession _existingSession(String id) => ConversationSession(
  id: id,
  title: 'Phiên agy',
  createdAt: DateTime(2026, 12, 26),
  updatedAt: DateTime(2026, 12, 26),
  status: AgentStatus.idle,
  currentPhase: AgentWorkflowPhase.contractDiscovery,
  steps: const [],
  subagentLanes: const [],
  filesTouched: const [],
  commandsRun: const [],
  totalInputTokens: 0,
  totalOutputTokens: 0,
  totalCacheTokens: 0,
  projectName: 'muop-agent',
  projectPath: '/work/muop-agent',
  selectedModel: 'agy:gemini-4-argon-medium',
  source: 'agy',
);

const _devModels = AgySandboxModelSet(
  accountId: 'sb-dev',
  label: 'Dev',
  modelIds: ['agy:gemini-4-argon-medium', 'agy:gemini-4-carbon-high'],
);

Future<void> _pumpCanvas(
  WidgetTester tester, {
  ConversationSession? session,
  bool isNewConversationMode = true,
  String selectedModel = 'agy:gemini-4-argon-medium',
  String? agyAccountId,
  Map<String, QuotaReport> quotaReports = const {},
  _FakePermissionRepo? permissionRepo,
  _FakeSandboxRepo? sandboxRepo,
  _FakeAccountStore? accountStore,
  String serverBaseUrl = 'http://test.local',
  Brightness brightness = Brightness.light,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF00897B),
        brightness: brightness,
      ),
      home: Scaffold(
        body: ChatCanvasView(
          session: session,
          projects: const <ProjectWorkspace>[],
          selectedProject: null,
          availableAgents: const ['Coordinator'],
          availableModels: const [
            'claude-cli:claude-sonnet-5-5',
            'agy:gemini-4-argon-medium',
            'agy:gemini-4-carbon-high',
          ],
          modelLabels: const {
            'claude-cli:claude-sonnet-5-5': 'Claude Sonnet 5.5',
            'agy:gemini-4-argon-medium': 'Gemini 4 Argon (Medium)',
            'agy:gemini-4-carbon-high': 'Gemini 4 Carbon (High)',
          },
          quotaScope: quotaScopeFromModel(selectedModel),
          quotaModel: selectedModel,
          quotaReports: quotaReports,
          selectedAgent: 'Coordinator',
          selectedModel: selectedModel,
          agyAccountId: agyAccountId,
          agySandboxModels: const [_devModels],
          agySandboxRepository: sandboxRepo,
          agyAccountStore: accountStore,
          permissionModeRepository: permissionRepo,
          connectEvents: const Stream.empty(),
          isNewConversationMode: isNewConversationMode,
          isSending: false,
          activeStream: null,
          peerHost: 'MacBook.local',
          serverBaseUrl: serverBaseUrl,
          isPeerSession: false,
          onSelectProject: (_) {},
          onSelectAgent: (_) {},
          onSelectModel: (_) {},
          onStartNewConversation: () {},
          onSendMessage: (_, _) {},
          onStopTurn: () {},
          onOpenFileBrowser: () {},
          onOpenChangesTab: () {},
          onInspectFileChange: (_, _) {},
          onDownloadFile: (_) {},
          onOpenDownloadedFile: (_) {},
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 250));
}

void main() {
  group('Permission mode helper', () {
    test('buildPermissionModeQueryUri và PostBody gắn đúng accountId / conversationId', () {
      final newSandbox = buildPermissionModeQueryUri(
        'http://test.local',
        provider: 'agy',
        accountId: 'sb-dev',
      );
      expect(newSandbox.queryParameters, {
        'provider': 'agy',
        'accountId': 'sb-dev',
      });

      final existing = buildPermissionModeQueryUri(
        'http://test.local',
        provider: 'agy',
        conversationId: 'conv-42',
      );
      expect(existing.queryParameters, {
        'provider': 'agy',
        'conversationId': 'conv-42',
      });

      final mainUri = buildPermissionModeQueryUri(
        'http://test.local',
        provider: 'agy',
        accountId: 'main',
      );
      expect(mainUri.queryParameters, {'provider': 'agy'});

      final claudeUri = buildPermissionModeQueryUri(
        'http://test.local',
        provider: 'claude',
        accountId: 'sb-dev',
        conversationId: 'conv-42',
      );
      expect(claudeUri.queryParameters, {'provider': 'claude'});

      expect(
        buildPermissionModePostBody(
          provider: 'agy',
          fullAccess: true,
          accountId: 'sb-dev',
        ),
        {'provider': 'agy', 'mode': 'full', 'accountId': 'sb-dev'},
      );
      expect(
        buildPermissionModePostBody(
          provider: 'agy',
          fullAccess: false,
          conversationId: 'conv-42',
        ),
        {'provider': 'agy', 'mode': 'ask', 'conversationId': 'conv-42'},
      );
    });

    test('parsePermissionModeGetResponse/PostResponse giữ lỗi tiếng Việt khi ok:false', () {
      const msg =
          'Tài khoản sandbox Dev chưa có hub (cần đăng nhập lại để ghi token vào keyring)';
      final getErr = parsePermissionModeGetResponse(
        200,
        jsonEncode({'ok': false, 'provider': 'agy', 'error': msg}),
      );
      expect(getErr.state, isNull);
      expect(getErr.error, msg);

      final getOk = parsePermissionModeGetResponse(
        200,
        jsonEncode({
          'ok': true,
          'provider': 'agy',
          'mode': 'full',
          'accountId': 'sb-dev',
          'editable': true,
        }),
      );
      expect(getOk.state?.fullAccess, isTrue);
      expect(getOk.state?.editable, isTrue);
      expect(getOk.accountId, 'sb-dev');
      expect(getOk.error, isNull);

      final postErr = parsePermissionModePostResponse(
        200,
        jsonEncode({'ok': false, 'provider': 'agy', 'error': msg}),
      );
      expect(postErr, msg);
      expect(
        parsePermissionModePostResponse(200, jsonEncode({'ok': true})),
        isNull,
      );
    });
  });

  group('PermissionModeChip theo tài khoản trong ChatCanvasView', () {
    testWidgets('chat mới sandbox gửi accountId trên GET và POST', (
      tester,
    ) async {
      final permRepo = _FakePermissionRepo(fullAccess: false);
      final sandboxRepo = _FakeSandboxRepo(
        quotaHandler: (_, _) async => _agyReport(weekly: 42, fiveHour: 15),
      );
      await _pumpCanvas(
        tester,
        agyAccountId: 'sb-dev',
        permissionRepo: permRepo,
        sandboxRepo: sandboxRepo,
        accountStore: _FakeAccountStore(),
      );

      expect(permRepo.fetchCalls.last.provider, 'agy');
      expect(permRepo.fetchCalls.last.accountId, 'sb-dev');
      expect(permRepo.fetchCalls.last.conversationId, isNull);
      expect(find.byTooltip('Quyền agy sandbox (sb-dev): Hỏi'), findsOneWidget);

      await tester.tap(find.byKey(const Key('permission-mode-chip-agy')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('permission-mode-full')));
      await tester.pumpAndSettle();

      expect(permRepo.saveCalls.last.provider, 'agy');
      expect(permRepo.saveCalls.last.fullAccess, isTrue);
      expect(permRepo.saveCalls.last.accountId, 'sb-dev');
      expect(permRepo.saveCalls.last.conversationId, isNull);
      expect(
        find.byTooltip('Quyền agy sandbox (sb-dev): Toàn quyền'),
        findsOneWidget,
      );
    });

    testWidgets('chat đã có gửi conversationId trên GET và POST', (
      tester,
    ) async {
      final permRepo = _FakePermissionRepo(fullAccess: true);
      final sandboxRepo = _FakeSandboxRepo();
      await _pumpCanvas(
        tester,
        session: _existingSession('conv-42'),
        isNewConversationMode: false,
        agyAccountId: 'sb-dev',
        permissionRepo: permRepo,
        sandboxRepo: sandboxRepo,
        accountStore: _FakeAccountStore(linkedAccountId: 'sb-dev'),
      );

      expect(permRepo.fetchCalls.last.provider, 'agy');
      expect(permRepo.fetchCalls.last.conversationId, 'conv-42');
      expect(permRepo.fetchCalls.last.accountId, isNull);

      await tester.tap(find.byKey(const Key('permission-mode-chip-agy')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('permission-mode-ask')));
      await tester.pumpAndSettle();

      expect(permRepo.saveCalls.last.conversationId, 'conv-42');
      expect(permRepo.saveCalls.last.accountId, isNull);
      expect(permRepo.saveCalls.last.fullAccess, isFalse);
    });

    testWidgets(
      'server trả ok:false (thiếu hub) hiện lỗi tiếng Việt tại chỗ và thử lại được',
      (tester) async {
        const missingHubMsg =
            'Tài khoản sandbox Dev chưa có hub (cần đăng nhập lại để ghi token vào keyring)';
        final permRepo = _FakePermissionRepo(
          fullAccess: false,
          fetchError: missingHubMsg,
        );
        final sandboxRepo = _FakeSandboxRepo(
          quotaHandler: (_, _) async => _agyReport(weekly: 42, fiveHour: 15),
        );
        await _pumpCanvas(
          tester,
          agyAccountId: 'sb-dev',
          permissionRepo: permRepo,
          sandboxRepo: sandboxRepo,
          accountStore: _FakeAccountStore(),
        );

        expect(find.byKey(const Key('permission-mode-retry')), findsOneWidget);
        expect(find.text(missingHubMsg), findsOneWidget);
        expect(
          find.byTooltip('$missingHubMsg. Bấm để thử lại'),
          findsOneWidget,
        );

        // Khi hub đã sẵn sàng, bấm thử lại sẽ tải lại đúng tài khoản sandbox
        permRepo.fetchError = null;
        await tester.tap(find.byKey(const Key('permission-mode-retry')));
        await tester.pumpAndSettle();

        expect(permRepo.fetchCalls.length, greaterThanOrEqualTo(2));
        expect(permRepo.fetchCalls.last.accountId, 'sb-dev');
        expect(
          find.byTooltip('Quyền agy sandbox (sb-dev): Hỏi'),
          findsOneWidget,
        );
      },
    );
  });

  group('Thanh quota đầu chat cho tài khoản sandbox', () {
    testWidgets(
      'dùng quota sandbox trên desktop & mobile, không dùng số của Main và không polling',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final permRepo = _FakePermissionRepo(fullAccess: false);
        final sandboxRepo = _FakeSandboxRepo(
          quotaHandler: (_, accountId) async {
            expect(accountId, 'sb-dev');
            return _agyReport(weekly: 42, fiveHour: 15);
          },
        );
        await _pumpCanvas(
          tester,
          agyAccountId: 'sb-dev',
          quotaReports: {'agy': _agyReport(weekly: 91, fiveHour: 88)},
          permissionRepo: permRepo,
          sandboxRepo: sandboxRepo,
          accountStore: _FakeAccountStore(),
          brightness: Brightness.dark,
        );

        // Vòng quota hiển thị số của sandbox (42% / 15%), không hiện số của Main (91% / 88%)
        expect(find.text('42%'), findsOneWidget);
        expect(find.text('15%'), findsOneWidget);
        expect(find.text('91%'), findsNothing);
        expect(find.text('88%'), findsNothing);
        expect(sandboxRepo.quotaCalls.length, 1);

        // Không polling bằng Timer
        await tester.pump(const Duration(seconds: 30));
        expect(sandboxRepo.quotaCalls.length, 1);

        // Đổi sang model agy khác cùng tài khoản sandbox không tải lại quota
        await _pumpCanvas(
          tester,
          selectedModel: 'agy:gemini-4-carbon-high',
          agyAccountId: 'sb-dev',
          quotaReports: {'agy': _agyReport(weekly: 91, fiveHour: 88)},
          permissionRepo: permRepo,
          sandboxRepo: sandboxRepo,
          accountStore: _FakeAccountStore(),
          brightness: Brightness.dark,
        );
        expect(sandboxRepo.quotaCalls.length, 1);
        expect(find.text('42%'), findsOneWidget);
        expect(find.text('15%'), findsOneWidget);
      },
    );

    testWidgets(
      'mở thẻ chọn CLI thì quota sandbox đầu chat tải lại, khớp với thẻ',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        var weekly = 42;
        final sandboxRepo = _FakeSandboxRepo(
          quotaHandler: (_, _) async =>
              _agyReport(weekly: weekly, fiveHour: 15),
        );
        await _pumpCanvas(
          tester,
          agyAccountId: 'sb-dev',
          quotaReports: {'agy': _agyReport(weekly: 91, fiveHour: 88)},
          permissionRepo: _FakePermissionRepo(fullAccess: false),
          sandboxRepo: sandboxRepo,
          accountStore: _FakeAccountStore(),
          brightness: Brightness.dark,
        );
        expect(find.text('42%'), findsOneWidget);
        final before = sandboxRepo.quotaCalls.length;

        // Quota Dev đổi (ví dụ vừa chạy xong một lượt): mở thẻ chọn CLI phải kéo số mới về thanh đầu chat
        weekly = 0;
        await tester.tap(find.byKey(const Key('model-selector-button')));
        await tester.pumpAndSettle();
        expect(sandboxRepo.quotaCalls.length, greaterThan(before));
        expect(find.text('42%'), findsNothing);
        expect(find.text('0%'), findsWidgets);
      },
    );

    testWidgets(
      'lỗi quota sandbox hiện — kèm tooltip lý do, không giả số Main',
      (tester) async {
        const quotaErr = 'Tài khoản sandbox Dev chưa có dữ liệu quota';
        final permRepo = _FakePermissionRepo(fullAccess: false);
        final sandboxRepo = _FakeSandboxRepo(
          quotaHandler: (_, _) async => const QuotaReport(
            provider: kQuotaProviderAgy,
            groups: [],
            error: quotaErr,
          ),
        );
        await _pumpCanvas(
          tester,
          agyAccountId: 'sb-dev',
          quotaReports: {'agy': _agyReport(weekly: 91, fiveHour: 88)},
          permissionRepo: permRepo,
          sandboxRepo: sandboxRepo,
          accountStore: _FakeAccountStore(),
        );

        expect(find.text('Quota —'), findsOneWidget);
        expect(find.byTooltip(quotaErr), findsOneWidget);
        expect(find.textContaining('91%'), findsNothing);
        expect(find.textContaining('88%'), findsNothing);
      },
    );

    testWidgets('fetchQuota ném lỗi vẫn hiện — kèm tooltip tiếng Việt', (
      tester,
    ) async {
      final permRepo = _FakePermissionRepo(fullAccess: false);
      final sandboxRepo = _FakeSandboxRepo(
        quotaHandler: (_, _) async => throw Exception('boom'),
      );
      await _pumpCanvas(
        tester,
        agyAccountId: 'sb-dev',
        quotaReports: {'agy': _agyReport(weekly: 91, fiveHour: 88)},
        permissionRepo: permRepo,
        sandboxRepo: sandboxRepo,
        accountStore: _FakeAccountStore(),
      );

      expect(find.text('Quota —'), findsOneWidget);
      expect(
        find.byTooltip('Không đọc được quota tài khoản sandbox'),
        findsOneWidget,
      );
      expect(find.textContaining('91%'), findsNothing);
      expect(find.textContaining('88%'), findsNothing);
    });

    testWidgets(
      'chuyển về Main hoặc chọn claude thì dùng quotaReports, không gọi sandbox',
      (tester) async {
        final permRepo = _FakePermissionRepo(fullAccess: false);
        final sandboxRepo = _FakeSandboxRepo(
          quotaHandler: (_, _) async => _agyReport(weekly: 42, fiveHour: 15),
        );
        await _pumpCanvas(
          tester,
          agyAccountId: null,
          quotaReports: {'agy': _agyReport(weekly: 91, fiveHour: 88)},
          permissionRepo: permRepo,
          sandboxRepo: sandboxRepo,
          accountStore: _FakeAccountStore(),
        );

        expect(sandboxRepo.quotaCalls, isEmpty);
        expect(find.textContaining('91%'), findsOneWidget);
        expect(find.textContaining('88%'), findsOneWidget);
        expect(
          find.byTooltip(
            'Quyền agy (cài đặt toàn cục, dùng chung với Antigravity IDE): Hỏi',
          ),
          findsOneWidget,
        );
      },
    );
  });
}
