import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/interactions/domain/interaction_entities.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/quota/data/quota_overview_repository.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_overview_entities.dart';
import 'package:muop_agent/features/quota/presentation/quota_overview_panel.dart';
import 'package:muop_agent/features/quota/presentation/quota_overview_screen.dart';
import 'package:muop_agent/features/quota/presentation/quota_overview_view.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

Map<String, dynamic> _bucketJson({
  required String bucketId,
  required String displayName,
  required String window,
  required double remainingPercent,
  String resetTime = '',
}) => {
  'bucketId': bucketId,
  'displayName': displayName,
  'description': '',
  'window': window,
  'remainingFraction': (remainingPercent / 100.0).clamp(0.0, 1.0),
  'remainingPercent': remainingPercent,
  'resetTime': resetTime,
};

Map<String, dynamic> _overviewJson({
  double fiveHourPct = 80,
  double weeklyPct = 55,
  bool includeWeekly = true,
  bool multiAgyGroups = false,
}) => {
  'items': [
    {
      'id': 'agy:main',
      'provider': 'agy',
      'cliName': 'Antigravity',
      'environment': 'Main',
      'accountId': '',
      'accountLabel': '',
      'account': 'a@gmail.com',
      'plan': 'Pro',
      'loggedIn': true,
      'enabled': true,
      'groups': multiAgyGroups
          ? [
              {
                'displayName': 'Gemini Models (Pro)',
                'description': '',
                'buckets': [
                  _bucketJson(
                    bucketId: 'gemini-5h',
                    displayName: '5 giờ',
                    window: '5h',
                    remainingPercent: fiveHourPct,
                  ),
                  _bucketJson(
                    bucketId: 'gemini-weekly',
                    displayName: 'Tuần',
                    window: 'weekly',
                    remainingPercent: weeklyPct,
                  ),
                ],
              },
              {
                'displayName': 'Claude and GPT models (Pro)',
                'description': '',
                'buckets': [
                  _bucketJson(
                    bucketId: 'claude-gpt-5h',
                    displayName: '5 giờ',
                    window: '5h',
                    remainingPercent: 60,
                  ),
                  _bucketJson(
                    bucketId: 'claude-gpt-weekly',
                    displayName: 'Tuần',
                    window: 'weekly',
                    remainingPercent: 40,
                  ),
                ],
              },
            ]
          : [
              {
                'displayName': 'Gemini Models (Pro)',
                'description': '',
                'buckets': [
                  _bucketJson(
                    bucketId: 'five_hour',
                    displayName: 'Phiên 5 giờ',
                    window: '5h',
                    remainingPercent: fiveHourPct,
                  ),
                  if (includeWeekly)
                    _bucketJson(
                      bucketId: 'seven_day',
                      displayName: 'Tuần',
                      window: 'weekly',
                      remainingPercent: weeklyPct,
                    ),
                ],
              },
            ],
      'error': '',
      'verificationUrl': '',
    },
  ],
};

class _FakeQuotaOverviewRepo implements QuotaOverviewRepository {
  _FakeQuotaOverviewRepo(this.reply);

  Future<CliQuotaOverview> Function(bool refresh) reply;
  final calls = <bool>[];

  @override
  Future<CliQuotaOverview> fetch({
    required String address,
    bool refresh = false,
  }) {
    calls.add(refresh);
    return reply(refresh);
  }
}

Widget _host(
  Widget child, {
  Size size = const Size(400, 800),
  bool disableAnimations = false,
  bool highContrast = false,
}) {
  return MaterialApp(
    theme: buildAppTheme(
      seedColor: const Color(0xFF4C8DFF),
      brightness: Brightness.dark,
    ),
    home: MediaQuery(
      data: MediaQueryData(
        size: size,
        disableAnimations: disableAnimations,
        highContrast: highContrast,
      ),
      child: Scaffold(
        body: SizedBox(width: size.width, height: size.height, child: child),
      ),
    ),
  );
}

ConversationSession _codexSession({
  int contextTokens = 28000,
  String contextModel = 'codex:gpt-6.2-sol',
}) {
  final now = DateTime(2026, 12, 31, 0, 50);
  return ConversationSession(
    id: 'session-codex-context',
    title: 'Codex context test',
    createdAt: now,
    updatedAt: now,
    status: AgentStatus.idle,
    currentPhase: AgentWorkflowPhase.contractDiscovery,
    steps: const [],
    subagentLanes: const [],
    filesTouched: const [],
    commandsRun: const [],
    totalInputTokens: 0,
    totalOutputTokens: 0,
    totalCacheTokens: 0,
    projectPath: '/tmp/project',
    projectName: 'project',
    contextTokens: contextTokens,
    contextModel: contextModel,
  );
}

Future<void> _pumpCodexChat(
  WidgetTester tester, {
  required Size size,
  required String selectedModel,
  required VoidCallback onOpenContextUsage,
  int contextTokens = 28000,
  String contextModel = 'codex:gpt-6.2-sol',
  Map<String, int> modelContextLimits = const {'codex:gpt-6.2-sol': 475000},
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF4C8DFF),
        brightness: Brightness.dark,
      ),
      home: Scaffold(
        body: SizedBox(
          width: size.width,
          height: size.height,
          child: ChatCanvasView(
            session: _codexSession(
              contextTokens: contextTokens,
              contextModel: contextModel,
            ),
            projects: const <ProjectWorkspace>[],
            selectedProject: null,
            availableAgents: const ['Coordinator'],
            availableModels: const [
              'codex:gpt-6.2-sol-low',
              'codex:gpt-6.2-sol-medium',
              'codex:gpt-6.2-sol-high',
            ],
            modelLabels: const {
              'codex:gpt-6.2-sol-low': 'GPT 6.2 Sol (Low)',
              'codex:gpt-6.2-sol-medium': 'GPT 6.2 Sol (Medium)',
              'codex:gpt-6.2-sol-high': 'GPT 6.2 Sol (High)',
            },
            modelContextLimits: modelContextLimits,
            quotaScope: 'codex',
            quotaModel: selectedModel,
            quotaReports: {
              'codex': QuotaReport.fromJson('codex', const {
                'groups': [
                  {
                    'displayName': 'Codex (plus)',
                    'buckets': [
                      {
                        'bucketId': 'five_hour',
                        'displayName': '5h',
                        'window': '5h',
                        'remainingPercent': 72,
                        'resetTime': '',
                      },
                    ],
                  },
                ],
              }),
            },
            selectedAgent: 'Coordinator',
            selectedModel: selectedModel,
            isNewConversationMode: false,
            isSending: false,
            activeStream: null,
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
            onOpenContextUsage: onOpenContextUsage,
            onFetchRetryConfig: (_) async => const ConversationRetryConfig(
              conversationId: 'session-codex-context',
            ),
            onSaveRetryConfig: (_) async => (ok: true, message: 'OK'),
          ),
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  group('CliQuotaOverview.fromJson & headerLine', () {
    test('parse đủ tài khoản Main/Sandbox và định dạng headerLine đúng', () {
      final overview = CliQuotaOverview.fromJson({
        'items': [
          {
            'id': 'agy:main',
            'provider': 'agy',
            'cliName': 'Antigravity',
            'environment': 'Main',
            'accountId': '',
            'accountLabel': '',
            'account': 'a@gmail.com',
            'plan': 'Pro',
            'loggedIn': true,
            'enabled': true,
            'groups': [
              {
                'displayName': 'Gemini Models (Pro)',
                'description': '',
                'buckets': [
                  _bucketJson(
                    bucketId: 'five_hour',
                    displayName: '5h',
                    window: '5h',
                    remainingPercent: 80,
                  ),
                  _bucketJson(
                    bucketId: 'seven_day',
                    displayName: 'Tuần',
                    window: 'weekly',
                    remainingPercent: 55,
                  ),
                ],
              },
            ],
            'error': '',
            'verificationUrl': '',
          },
          {
            'id': 'agy:sb-0123456789ab',
            'provider': 'agy',
            'cliName': 'Antigravity',
            'environment': 'Sandbox',
            'accountId': 'sb-0123456789ab',
            'accountLabel': 'Dev',
            'account': 'b@gmail.com',
            'plan': 'Pro',
            'loggedIn': true,
            'enabled': true,
            'groups': const [],
            'error': '',
            'verificationUrl': '',
          },
          {
            'id': 'claude:main',
            'provider': 'claude',
            'cliName': 'Claude Code',
            'environment': 'Main',
            'accountId': '',
            'accountLabel': '',
            'account': 'c@gmail.com',
            'plan': 'max',
            'loggedIn': true,
            'enabled': true,
            'groups': const [],
            'error': '',
            'verificationUrl': '',
          },
          {
            'id': 'codex:main',
            'provider': 'codex',
            'cliName': 'Codex',
            'environment': 'Main',
            'accountId': '',
            'accountLabel': '',
            'account': '',
            'plan': '',
            'loggedIn': false,
            'enabled': true,
            'groups': const [],
            'error': 'Chưa có dữ liệu',
            'verificationUrl': '',
          },
        ],
      });

      expect(overview.ok, isTrue);
      expect(overview.items, hasLength(4));
      expect(overview.items[0].headerLine, 'Antigravity · Main · a@gmail.com');
      expect(
        overview.items[1].headerLine,
        'Antigravity · Sandbox (Dev) · b@gmail.com',
      );
      expect(overview.items[2].headerLine, 'Claude Code · Main · c@gmail.com');
      expect(overview.items[3].headerLine, 'Codex · Main · Mặc định');

      final firstGroup = overview.items[0].groups.single;
      final fiveHour = CliQuotaOverviewItem.findFiveHourBucket(firstGroup);
      final weekly = CliQuotaOverviewItem.findWeeklyBucket(firstGroup);
      expect(fiveHour, isA<ModelQuotaBucket>());
      expect(weekly, isA<ModelQuotaBucket>());
      expect(fiveHour?.remainingPercent, 80);
      expect(weekly?.remainingPercent, 55);

      expect(CliQuotaOverview.fromJson(const {}).ok, isFalse);
      expect(
        CliQuotaOverview.fromJson(const {'ok': false, 'items': []}).ok,
        isFalse,
      );
    });
  });

  group('QuotaOverviewView', () {
    testWidgets('hiện đủ 2 hàng 5h và Tuần kèm phần trăm', (tester) async {
      final repo = _FakeQuotaOverviewRepo(
        (_) async => CliQuotaOverview.fromJson(
          _overviewJson(fiveHourPct: 80, weeklyPct: 55, includeWeekly: true),
        ),
      );
      await tester.pumpWidget(
        _host(QuotaOverviewView(serverAddress: 'x', repository: repo)),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('quota-overview-list')), findsOneWidget);
      expect(find.text('Antigravity · Main · a@gmail.com'), findsOneWidget);
      expect(find.text('5h'), findsOneWidget);
      expect(find.text('80%'), findsOneWidget);
      expect(find.text('Tuần'), findsOneWidget);
      expect(find.text('55%'), findsOneWidget);
      expect(repo.calls, [false]);
    });

    testWidgets('chỉ có bucket 5h thì chỉ hiện hàng 5h, ẩn hàng Tuần', (
      tester,
    ) async {
      final repo = _FakeQuotaOverviewRepo(
        (_) async => CliQuotaOverview.fromJson(
          _overviewJson(fiveHourPct: 72, includeWeekly: false),
        ),
      );
      await tester.pumpWidget(
        _host(QuotaOverviewView(serverAddress: 'x', repository: repo)),
      );
      await tester.pumpAndSettle();

      expect(find.text('5h'), findsOneWidget);
      expect(find.text('72%'), findsOneWidget);
      expect(find.text('Tuần'), findsNothing);
    });

    testWidgets(
      'Antigravity có 2 nhóm model thì hiện đủ cả 2 nhóm con kèm 5h và Tuần',
      (tester) async {
        final repo = _FakeQuotaOverviewRepo(
          (_) async => CliQuotaOverview.fromJson(
            _overviewJson(
              fiveHourPct: 85,
              weeklyPct: 65,
              multiAgyGroups: true,
            ),
          ),
        );
        await tester.pumpWidget(
          _host(QuotaOverviewView(serverAddress: 'x', repository: repo)),
        );
        await tester.pumpAndSettle();

        expect(find.text('Gemini Models (Pro)'), findsOneWidget);
        expect(find.text('Claude and GPT models (Pro)'), findsOneWidget);
        expect(find.text('5h'), findsNWidgets(2));
        expect(find.text('Tuần'), findsNWidgets(2));
        expect(find.text('85%'), findsOneWidget);
        expect(find.text('65%'), findsOneWidget);
        expect(find.text('60%'), findsOneWidget);
        expect(find.text('40%'), findsOneWidget);
      },
    );

    testWidgets(
      'bấm Làm mới hiện "Đang làm mới…" ngay trong 1 frame, giữ dữ liệu cũ rồi cập nhật số mới',
      (tester) async {
        Completer<CliQuotaOverview>? pending;
        final repo = _FakeQuotaOverviewRepo((refresh) {
          if (!refresh) {
            return Future.value(
              CliQuotaOverview.fromJson(
                _overviewJson(fiveHourPct: 80, weeklyPct: 55),
              ),
            );
          }
          pending = Completer<CliQuotaOverview>();
          return pending!.future;
        });
        await tester.pumpWidget(
          _host(QuotaOverviewView(serverAddress: 'x', repository: repo)),
        );
        await tester.pumpAndSettle();

        expect(find.text('80%'), findsOneWidget);
        expect(find.text('55%'), findsOneWidget);

        await tester.tap(find.byKey(const Key('quota-overview-refresh')));
        await tester.pump();

        expect(
          find.byKey(const Key('quota-overview-refreshing')),
          findsOneWidget,
        );
        expect(find.text('Đang làm mới…'), findsOneWidget);
        expect(find.byKey(const Key('quota-overview-refresh')), findsNothing);
        // Dữ liệu cũ vẫn giữ nguyên cho tới khi máy chủ trả lời
        expect(find.text('80%'), findsOneWidget);
        expect(find.text('55%'), findsOneWidget);
        expect(repo.calls, [false, true]);

        pending!.complete(
          CliQuotaOverview.fromJson(
            _overviewJson(fiveHourPct: 45, weeklyPct: 30),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('quota-overview-refreshing')), findsNothing);
        expect(find.byKey(const Key('quota-overview-refresh')), findsOneWidget);
        expect(find.text('45%'), findsOneWidget);
        expect(find.text('30%'), findsOneWidget);
      },
    );

    testWidgets('trạng thái lỗi hiện nút Thử lại và bấm Thử lại thành công', (
      tester,
    ) async {
      Completer<CliQuotaOverview>? retry;
      final repo = _FakeQuotaOverviewRepo((refresh) {
        if (!refresh) {
          return Future.value(
            CliQuotaOverview.error('Không kết nối được máy chủ quota'),
          );
        }
        retry = Completer<CliQuotaOverview>();
        return retry!.future;
      });
      await tester.pumpWidget(
        _host(QuotaOverviewView(serverAddress: 'x', repository: repo)),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('quota-overview-error')), findsOneWidget);
      expect(find.text('Không kết nối được máy chủ quota'), findsOneWidget);
      expect(find.text('Thử lại'), findsOneWidget);

      await tester.tap(find.byKey(const Key('quota-overview-retry')));
      await tester.pump();

      expect(find.text('Đang thử lại…'), findsOneWidget);
      expect(
        tester
            .widget<OutlinedButton>(
              find.byKey(const Key('quota-overview-retry')),
            )
            .onPressed,
        isNull,
      );

      retry!.complete(
        CliQuotaOverview.fromJson(_overviewJson(fiveHourPct: 90, weeklyPct: 75)),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('quota-overview-list')), findsOneWidget);
      expect(find.text('90%'), findsOneWidget);
      expect(repo.calls, [false, true]);
    });

    testWidgets('trạng thái rỗng hiện chữ tiếng Việt rõ ràng', (tester) async {
      final repo = _FakeQuotaOverviewRepo(
        (_) async => const CliQuotaOverview(ok: true, items: []),
      );
      await tester.pumpWidget(
        _host(QuotaOverviewView(serverAddress: 'x', repository: repo)),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('quota-overview-empty')), findsOneWidget);
      expect(
        find.text('Chưa có tài khoản CLI nào để hiển thị quota.'),
        findsOneWidget,
      );
    });
  });

  group('QuotaOverviewSlot & QuotaOverviewScreen', () {
    testWidgets(
      'QuotaOverviewSlot đóng không dựng panel, mở rộng 340 và hỗ trợ reduceMotion + highContrast',
      (tester) async {
        final repo = _FakeQuotaOverviewRepo(
          (_) async => CliQuotaOverview.fromJson(
            _overviewJson(fiveHourPct: 80, weeklyPct: 55),
          ),
        );
        var closed = 0;

        Widget buildSlot(bool open) => _host(
          Row(
            children: [
              const Expanded(child: SizedBox.expand()),
              QuotaOverviewSlot(
                open: open,
                serverAddress: 'x',
                repository: repo,
                onClose: () => closed++,
              ),
            ],
          ),
          size: const Size(1000, 700),
          disableAnimations: true,
          highContrast: true,
        );

        await tester.pumpWidget(buildSlot(false));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('quota-overview-panel')), findsNothing);
        expect(repo.calls, isEmpty);

        await tester.pumpWidget(buildSlot(true));
        await tester.pump();
        expect(find.byKey(const Key('quota-overview-panel')), findsOneWidget);
        expect(
          tester.getSize(find.byKey(const Key('quota-overview-panel'))).width,
          340,
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('quota-overview-list')), findsOneWidget);
        expect(repo.calls, [false]);
        expect(tester.takeException(), isNull);

        await tester.tap(find.byKey(const Key('quota-overview-close')));
        expect(closed, 1);

        await tester.pumpWidget(buildSlot(false));
        await tester.pump();
        expect(find.byKey(const Key('quota-overview-panel')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'QuotaOverviewScreen trên viewport mobile 360x640 hiển thị đúng và không tràn layout',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final repo = _FakeQuotaOverviewRepo(
          (_) async => CliQuotaOverview.fromJson(
            _overviewJson(
              fiveHourPct: 80,
              weeklyPct: 55,
              multiAgyGroups: true,
            ),
          ),
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(
              seedColor: const Color(0xFF4C8DFF),
              brightness: Brightness.dark,
            ),
            home: QuotaOverviewScreen(serverAddress: 'x', repository: repo),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Quota các CLI'), findsOneWidget);
        expect(find.byKey(const Key('quota-overview-list')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('resolveModelContextLimit & chip context trong ChatCanvasView', () {
    test('resolveModelContextLimit bỏ hậu tố effort và sandbox cho Codex', () {
      const limits = {'codex:gpt-6.2-sol': 475000};
      expect(
        resolveModelContextLimit(limits, 'codex:gpt-6.2-sol-high'),
        475000,
      );
      expect(
        resolveModelContextLimit(
          limits,
          'codex:gpt-6.2-sol-high@sb-1234567890ab',
        ),
        475000,
      );
      expect(
        resolveModelContextLimit(
          limits,
          'unknown-model',
          'codex:gpt-6.2-sol-medium@sb-abcdef012345',
        ),
        475000,
      );
      expect(resolveModelContextLimit(limits, 'unknown-model'), 0);
      expect(resolveModelContextLimit(const {}, 'codex:gpt-6.2-sol-high'), 0);
    });

    testWidgets(
      'Desktop (1200x800): chip context Codex hiện 28K / 475K và gọi onOpenContextUsage',
      (tester) async {
        var opened = 0;
        await _pumpCodexChat(
          tester,
          size: const Size(1200, 800),
          selectedModel: 'codex:gpt-6.2-sol-high',
          onOpenContextUsage: () => opened++,
        );

        final chip = find.byKey(const Key('composer-context-chip'));
        expect(chip, findsOneWidget);
        expect(
          find.descendant(of: chip, matching: find.text('28K / 475K')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        await tester.tap(chip);
        await tester.pump();
        expect(opened, 1);
      },
    );

    testWidgets(
      'Mobile compact (380x700): chip context Codex (có hậu tố sandbox) hiện % và gọi onOpenContextUsage không tràn',
      (tester) async {
        var opened = 0;
        await _pumpCodexChat(
          tester,
          size: const Size(380, 700),
          selectedModel: 'codex:gpt-6.2-sol-high@sb-1234567890ab',
          onOpenContextUsage: () => opened++,
        );

        final chip = find.byKey(const Key('composer-context-chip'));
        expect(chip, findsOneWidget);
        expect(
          find.descendant(of: chip, matching: find.text('6%')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        await tester.tap(chip);
        await tester.pump();
        expect(opened, 1);
      },
    );
  });
}
