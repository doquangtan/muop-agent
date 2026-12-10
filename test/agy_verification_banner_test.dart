import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/agy_auth/data/agy_verification_api.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_auth_entities.dart';
import 'package:muop_agent/features/agy_auth/presentation/agy_verification_banner.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/chat/presentation/quota_detail_sheet.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

const _verifyUrl =
    'https://accounts.google.com/v3/signin/continue?plt=test123&continue=https://developers.google.com/gemini-code-assist/auth/auth_success_gemini';

void main() {
  Widget wrap(Widget child) => MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: Scaffold(body: child),
      );

  ConversationSession agySession(String id, {String source = 'agy'}) =>
      ConversationSession(
        id: id,
        title: 'Phiên test',
        createdAt: DateTime(2026, 12, 9, 14),
        updatedAt: DateTime(2026, 12, 9, 14, 5),
        status: AgentStatus.completed,
        currentPhase: AgentWorkflowPhase.contractDiscovery,
        steps: const [],
        subagentLanes: const [],
        filesTouched: const [],
        commandsRun: const [],
        totalInputTokens: 0,
        totalOutputTokens: 0,
        totalCacheTokens: 0,
        source: source,
      );

  Future<void> pumpCanvas(
    WidgetTester tester, {
    required String quotaScope,
    required Map<String, QuotaReport> quotaReports,
    ChatTurnStreamState? activeStream,
    String source = 'agy',
    Future<AgyVerificationRecheckResult> Function()? onRecheck,
  }) async {
    tester.view.physicalSize = const Size(1200, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      wrap(
        ChatCanvasView(
          session: agySession('conv-1', source: source),
          projects: const <ProjectWorkspace>[],
          selectedProject: null,
          availableAgents: const ['Coordinator'],
          availableModels: const ['agy:gemini-4-neon-high'],
          quotaScope: quotaScope,
          quotaReports: quotaReports,
          selectedAgent: 'Coordinator',
          selectedModel: quotaScope == 'claude'
              ? 'claude-cli:sonnet'
              : 'agy:gemini-4-neon-high',
          isNewConversationMode: false,
          isSending: false,
          activeStream: activeStream,
          onRecheckAgyVerification: onRecheck,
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
    );
    await tester.pump(const Duration(milliseconds: 300));
  }

  group('Entity JSON parsing for verificationUrl', () {
    test('parses verificationUrl on QuotaReport, ChatTurnStreamState, AgyAuthState', () {
      final quota = QuotaReport.fromJson('agy', {
        'provider': 'agy',
        'groups': const [],
        'error': 'Cần xác minh tài khoản Antigravity (Verification Required)',
        'verificationUrl': _verifyUrl,
      });
      expect(quota.needsVerification, isTrue);
      expect(quota.verificationUrl, _verifyUrl);

      final stream = ChatTurnStreamState.fromJson({
        'conversationId': 'c1',
        'projectPath': '/tmp',
        'userPrompt': 'hi',
        'streamingText': '',
        'isRunning': false,
        'activeStepType': 'verification_required',
        'startedAt': '2026-12-09T07:45:00Z',
        'error': 'Verification Required',
        'verificationUrl': _verifyUrl,
      });
      expect(stream.needsVerification, isTrue);
      expect(stream.verificationUrl, _verifyUrl);
      expect(stream.toJson()['verificationUrl'], _verifyUrl);

      final auth = AgyAuthState.fromJson({
        'ok': true,
        'loggedIn': true,
        'phase': 'logged_in',
        'error': '',
        'verificationUrl': _verifyUrl,
        'verificationMessage': 'Verify your account to continue.',
      });
      expect(auth.needsVerification, isTrue);
      expect(auth.verificationUrl, _verifyUrl);
      expect(auth.displayed.verificationUrl, _verifyUrl);
    });
  });

  group('AgyVerificationBanner', () {
    testWidgets('bấm Mở link xác minh gọi urlLauncher với đúng URL', (tester) async {
      Uri? launched;
      await tester.pumpWidget(
        wrap(
          AgyVerificationBanner(
            url: _verifyUrl,
            urlLauncher: (uri) async {
              launched = uri;
              return true;
            },
          ),
        ),
      );

      expect(find.byKey(const Key('agy-verification-open-url')), findsOneWidget);
      expect(find.byKey(const Key('agy-verification-copy-url')), findsOneWidget);

      await tester.tap(find.byKey(const Key('agy-verification-open-url')));
      await tester.pump();

      expect(launched, Uri.parse(_verifyUrl));
    });

    testWidgets(
      'bấm Kiểm tra lại: hiện trạng thái đang kiểm tra ngay, cập nhật link mới và không kẹt khi lỗi',
      (tester) async {
        final completer = Completer<AgyVerificationRecheckResult>();
        Uri? launched;
        await tester.pumpWidget(
          wrap(
            AgyVerificationBanner(
              url: _verifyUrl,
              onRecheck: () => completer.future,
              urlLauncher: (uri) async {
                launched = uri;
                return true;
              },
            ),
          ),
        );

        final recheckBtn = find.byKey(const Key('agy-verification-recheck'));
        expect(recheckBtn, findsOneWidget);

        // Bấm -> phản hồi ngay trong khung hình đầu (bận + khóa nút)
        await tester.tap(recheckBtn);
        await tester.pump();
        expect(find.text('Đang kiểm tra…'), findsOneWidget);
        final btnWidget = tester.widget<OutlinedButton>(recheckBtn);
        expect(btnWidget.onPressed, isNull);

        // Server trả về vẫn chưa xác minh kèm URL mới
        const refreshedUrl = 'https://accounts.google.com/v3/signin/continue?plt=refreshed456';
        completer.complete(
          const AgyVerificationRecheckResult(
            ok: true,
            verified: false,
            verificationUrl: refreshedUrl,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Đang kiểm tra…'), findsNothing);
        expect(find.byKey(const Key('agy-verification-feedback')), findsOneWidget);
        expect(tester.widget<OutlinedButton>(recheckBtn).onPressed, isNotNull);

        // Bấm mở link bây giờ phải dùng URL mới
        await tester.tap(find.byKey(const Key('agy-verification-open-url')));
        await tester.pump();
        expect(launched, Uri.parse(refreshedUrl));
      },
    );

    testWidgets('khi thiếu URL chỉ hiện nút Kiểm tra lấy link, không hiện nút mở link rỗng', (tester) async {
      await tester.pumpWidget(
        wrap(
          AgyVerificationBanner(
            url: '',
            message: 'Verify your account to continue.',
            onRecheck: () async => const AgyVerificationRecheckResult(
              ok: false,
              verified: false,
              error: 'Mất kết nối máy chủ',
            ),
          ),
        ),
      );

      expect(find.byKey(const Key('agy-verification-open-url')), findsNothing);
      expect(find.text('Kiểm tra lấy link'), findsOneWidget);

      await tester.tap(find.byKey(const Key('agy-verification-recheck')));
      await tester.pumpAndSettle();

      // Lỗi không làm kẹt trạng thái bận và hiện rõ thông báo tiếng Việt
      expect(find.text('Đang kiểm tra…'), findsNothing);
      expect(find.text('Mất kết nối máy chủ'), findsOneWidget);
    });
  });

  group('Tích hợp màn hình chat & quota', () {
    testWidgets(
      'ChatCanvasView hiện banner xác minh và chip Cần xác minh khi quota agy báo Verification Required',
      (tester) async {
        await pumpCanvas(
          tester,
          quotaScope: kQuotaProviderAgy,
          quotaReports: {
            kQuotaProviderAgy: const QuotaReport(
              provider: kQuotaProviderAgy,
              groups: [],
              error: 'Cần xác minh tài khoản Antigravity (Verification Required)',
              verificationUrl: _verifyUrl,
            ),
          },
        );

        expect(find.byKey(const Key('agy-verification-banner')), findsOneWidget);
        expect(find.byKey(const Key('agy-verification-open-url')), findsOneWidget);
        expect(find.byKey(const Key('quota-verification-chip')), findsOneWidget);
      },
    );

    testWidgets(
      'ChatCanvasView hiện nút mở link trong cả thanh ghim lẫn thẻ lỗi stream khi lượt agy lỗi xác minh',
      (tester) async {
        await pumpCanvas(
          tester,
          quotaScope: kQuotaProviderAgy,
          quotaReports: const {},
          activeStream: ChatTurnStreamState(
            conversationId: 'conv-1',
            projectPath: '/tmp',
            userPrompt: 'tiếp tục',
            streamingText: '',
            isRunning: false,
            activeStepType: 'verification_required',
            startedAt: DateTime(2026, 12, 9, 14, 41),
            error: 'Cần xác minh tài khoản Antigravity (Verification Required)',
            verificationUrl: _verifyUrl,
          ),
        );

        expect(find.byKey(const Key('agy-verification-banner')), findsOneWidget);
        expect(find.byKey(const Key('stream-verification-open-url')), findsOneWidget);
      },
    );

    testWidgets('phiên Claude thuần không bị hiện banner xác minh của agy', (tester) async {
      await pumpCanvas(
        tester,
        quotaScope: kQuotaProviderClaude,
        source: 'claude-cli',
        quotaReports: {
          kQuotaProviderAgy: const QuotaReport(
            provider: kQuotaProviderAgy,
            groups: [],
            error: 'Verification Required',
            verificationUrl: _verifyUrl,
          ),
        },
      );

      expect(find.byKey(const Key('agy-verification-banner')), findsNothing);
    });

    testWidgets('QuotaDetailSheet hiện nút mở link xác minh cho mục agy', (tester) async {
      await tester.pumpWidget(
        wrap(
          const QuotaDetailSheet(
            reports: [
              QuotaReport(
                provider: kQuotaProviderAgy,
                groups: [],
                error: 'Cần xác minh tài khoản Antigravity (Verification Required)',
                verificationUrl: _verifyUrl,
              ),
            ],
          ),
        ),
      );

      expect(find.byKey(const Key('agy-verification-banner')), findsOneWidget);
      expect(find.byKey(const Key('agy-verification-open-url')), findsOneWidget);
    });
  });
}
