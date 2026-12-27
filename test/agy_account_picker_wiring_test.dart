import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_auth_entities.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_sandbox_entities.dart';
import 'package:muop_agent/features/chat/data/chat_repository_impl.dart';
import 'package:muop_agent/features/chat/domain/outgoing_message.dart';
import 'package:muop_agent/features/chat/presentation/agy_account_picker.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

class _FakeSandboxRepo implements AgySandboxRepository {
  final accounts = const [
    AgySandboxAccount(
      id: 'sb-work',
      label: 'Công việc',
      email: 'work@example.com',
      loggedIn: true,
      enabled: true,
    ),
  ];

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
  ) async => AgySandboxResult.success(accounts);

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

class _FakeAccountStore implements ConversationAgyAccountStore {
  String? current;

  @override
  Future<AgySandboxResult<String?>> fetchAccount(
    String serverAddress,
    String conversationId,
  ) async => AgySandboxResult.success(current);

  @override
  Future<AgySandboxResult<String?>> setAccount(
    String serverAddress,
    String conversationId,
    String? accountId,
  ) async => AgySandboxResult.success(current = accountId);
}

Future<void> _pump(
  WidgetTester tester, {
  required String model,
  required bool newConversation,
  ConversationSession? session,
  String? agyAccountId,
  ValueChanged<String?>? onAgyAccountChanged,
  _FakeAccountStore? store,
}) async {
  tester.view.physicalSize = const Size(1400, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF4C8DFF),
        brightness: Brightness.dark,
      ),
      home: Scaffold(
        body: ChatCanvasView(
          session: session,
          projects: const <ProjectWorkspace>[],
          selectedProject: null,
          availableAgents: const ['Coordinator'],
          availableModels: [model],
          quotaScope: 'agy',
          quotaReports: const {},
          selectedAgent: 'Coordinator',
          selectedModel: model,
          isNewConversationMode: newConversation,
          isSending: false,
          activeStream: null,
          agyAccountId: agyAccountId,
          onAgyAccountChanged: onAgyAccountChanged,
          agySandboxRepository: _FakeSandboxRepo(),
          agyAccountStore: store ?? _FakeAccountStore(),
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
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  group('picker trong composer', () {
    testWidgets('không còn picker trong composer, kể cả với model agy:', (
      tester,
    ) async {
      // Chọn tài khoản agy đã chuyển sang menu chọn CLI (`Agy · <tên>`), không đặt trong khung chat nữa
      await _pump(tester, model: 'agy:gemini-3', newConversation: true);
      expect(find.byKey(const Key('agy-account-picker')), findsNothing);
      expect(find.byKey(const Key('agy-account-selector')), findsNothing);
    });

    testWidgets('ẩn hẳn với model claude-cli:', (tester) async {
      await _pump(
        tester,
        model: 'claude-cli:claude-sonnet-5-5',
        newConversation: true,
      );
      expect(find.byKey(const Key('agy-account-picker')), findsNothing);
    });

    testWidgets('ẩn với model codex: và peer:', (tester) async {
      await _pump(tester, model: 'codex:gpt-5-high', newConversation: true);
      expect(find.byKey(const Key('agy-account-picker')), findsNothing);
      await _pump(tester, model: 'peer:agy:gemini', newConversation: true);
      expect(find.byKey(const Key('agy-account-picker')), findsNothing);
    });
  });

  group('payload chat:send / POST /api/chat/send', () {
    Map<String, dynamic> build(String model, String? account) =>
        buildChatSendPayload(
          prompt: 'hi',
          projectPath: '/p',
          model: model,
          clientMessageId: 'c1',
          agyAccountId: account,
        );

    test('chọn sandbox với model agy thì có agyAccountId', () {
      expect(build('agy:gemini-3', 'sb-work')[kAgyAccountSendField], 'sb-work');
    });

    test('tài khoản chính (null hoặc rỗng) thì không có trường', () {
      expect(
        build('agy:gemini-3', null).containsKey(kAgyAccountSendField),
        false,
      );
      expect(
        build('agy:gemini-3', '').containsKey(kAgyAccountSendField),
        false,
      );
    });

    test('model không phải agy thì không gửi dù có chọn', () {
      for (final m in [
        'claude-cli:claude-sonnet-5-5',
        'codex:gpt-5',
        'peer:agy:x',
      ]) {
        expect(build(m, 'sb-work').containsKey(kAgyAccountSendField), false);
      }
    });
  });

  test('OutgoingMessage giữ agyAccountId qua copyWith (thử lại)', () {
    final m = OutgoingMessage(
      id: 'c1',
      text: 'hi',
      images: const [],
      targetKey: 'draft',
      projectPath: '/p',
      model: 'agy:gemini-3',
      agentName: 'Coordinator',
      createdAt: DateTime(2026, 12, 26),
      agyAccountId: 'sb-work',
    );
    expect(m.copyWith(status: OutgoingStatus.failed).agyAccountId, 'sb-work');
  });
}
