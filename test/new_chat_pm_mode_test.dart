
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/data/chat_repository_impl.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/domain/chat_repository.dart';
import 'package:muop_agent/features/chat/domain/outgoing_message.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';

/// Ghi lại lệnh gửi để kiểm `pmMode` có đi tới repository không.
class _RecordingChatRepo implements ChatRepository {
  final sent = <Map<Symbol, dynamic>>[];

  @override
  Future<ChatSendResult> sendRemoteChatPrompt({
    required String address,
    required String prompt,
    required String projectPath,
    String? conversationId,
    String? agentName,
    String? model,
    List<ChatImageAttachment> images = const [],
    String? clientMessageId,
    bool pmMode = false,
  }) async {
    sent.add({#conversationId: conversationId, #model: model, #pmMode: pmMode});
    return ChatSendResult(
      ok: true,
      conversationId: 'new-conv',
      projectPath: projectPath,
      clientMessageId: clientMessageId ?? '',
      status: ChatSendStatus.accepted,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FeatureRepo extends DelegationRepository {
  _FeatureRepo(this.featureEnabled);

  final bool? featureEnabled;
  int calls = 0;

  @override
  Future<bool?> fetchPmFeatureEnabled(String address) async {
    calls++;
    return featureEnabled;
  }
}

Future<void> _pump(
  WidgetTester tester, {
  required bool newConversation,
  required bool pmMode,
  required ValueChanged<bool>? onChanged,
  DelegationRepository? repo,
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
          session: null,
          projects: const <ProjectWorkspace>[],
          selectedProject: null,
          availableAgents: const ['Coordinator'],
          availableModels: const ['claude-cli:claude-sonnet-5-5-high'],
          quotaScope: 'claude',
          quotaReports: const {},
          selectedAgent: 'Coordinator',
          selectedModel: 'claude-cli:claude-sonnet-5-5-high',
          isNewConversationMode: newConversation,
          isSending: false,
          activeStream: null,
          serverBaseUrl: 'http://localhost:8787',
          pmPlansRepository: repo ?? _FeatureRepo(true),
          newChatPmMode: pmMode,
          onNewChatPmModeChanged: onChanged,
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
  group('payload POST /api/chat/send', () {
    test('pmMode chỉ có khi bật', () {
      final off = buildChatSendPayload(prompt: 'hi', projectPath: '/p');
      expect(off.containsKey('pmMode'), isFalse);
      final on = buildChatSendPayload(
        prompt: 'hi',
        projectPath: '/p',
        pmMode: true,
      );
      expect(on['pmMode'], true);
    });
  });

  group('dispatchChatPrompt', () {
    Future<_RecordingChatRepo> run({
      required String conversationId,
      required bool pm,
    }) async {
      final repo = _RecordingChatRepo();
      await dispatchChatPrompt(
        repo: repo,
        address: 'http://localhost:8787',
        prompt: 'làm đi',
        projectPath: '/p',
        conversationId: conversationId,
        model: 'claude-cli:claude-sonnet-5-5-high',
        conversationSource: conversationId.isEmpty ? '' : 'claude-cli',
        newChatPmMode: pm,
      );
      return repo;
    }

    test('chat mới bật PM thì gửi pmMode=true', () async {
      final repo = await run(conversationId: '', pm: true);
      expect(repo.sent.single[#pmMode], true);
    });

    test('chat mới không bật PM thì không gửi pmMode', () async {
      final repo = await run(conversationId: '', pm: false);
      expect(repo.sent.single[#pmMode], false);
    });

    test(
      'conversation có sẵn không bao giờ gắn pmMode theo cờ chat mới',
      () async {
        final repo = await run(conversationId: 'c1', pm: true);
        expect(repo.sent.single[#pmMode], false);
      },
    );
  });

  test('OutgoingMessage giữ pmMode khi copyWith (gửi lại)', () {
    final m = OutgoingMessage(
      id: 'x',
      text: 't',
      images: const [],
      targetKey: 'd',
      projectPath: '/p',
      model: 'm',
      agentName: 'a',
      createdAt: DateTime.utc(2026),
      pmMode: true,
    );
    expect(m.copyWith(status: OutgoingStatus.failed).pmMode, isTrue);
  });

  group('nút PM trong khung chat mới', () {
    testWidgets('hiện ở chat mới, bấm báo bật rồi tắt qua callback', (
      tester,
    ) async {
      final changes = <bool>[];
      await _pump(
        tester,
        newConversation: true,
        pmMode: false,
        onChanged: changes.add,
      );
      final chip = find.byKey(const Key('new-chat-pm-mode-chip'));
      expect(chip, findsOneWidget);
      expect(find.text('PM'), findsOneWidget);
      await tester.tap(chip);
      await tester.pump();
      expect(changes, [true]);

      await _pump(
        tester,
        newConversation: true,
        pmMode: true,
        onChanged: changes.add,
      );
      expect(find.text('PM · chat mới'), findsOneWidget);
      await tester.tap(find.byKey(const Key('new-chat-pm-mode-chip')));
      await tester.pump();
      expect(changes, [true, false]);
      expect(tester.takeException(), isNull);
    });

    testWidgets('ẩn khi không phải chat mới hoặc không có callback', (
      tester,
    ) async {
      await _pump(
        tester,
        newConversation: false,
        pmMode: false,
        onChanged: (_) {},
      );
      expect(find.byKey(const Key('new-chat-pm-mode-chip')), findsNothing);
      await _pump(
        tester,
        newConversation: true,
        pmMode: false,
        onChanged: null,
      );
      expect(find.byKey(const Key('new-chat-pm-mode-chip')), findsNothing);
    });

    testWidgets('tính năng PM tắt trong Cài đặt: báo lỗi, không bật', (
      tester,
    ) async {
      final changes = <bool>[];
      await _pump(
        tester,
        newConversation: true,
        pmMode: false,
        onChanged: changes.add,
        repo: _FeatureRepo(false),
      );
      await tester.tap(find.byKey(const Key('new-chat-pm-mode-chip')));
      await tester.pump();
      expect(changes, isEmpty);
      expect(
        find.text('PM Mode đang tắt trong Cài đặt → Điều phối model.'),
        findsOneWidget,
      );
    });
  });
}
