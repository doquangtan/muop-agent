import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';

Future<void> pumpCanvas(
  WidgetTester tester, {
  String selectedModel = 'claude-cli:claude-sonnet-5-5',
  ValueChanged<String>? onSelected,
  Map<String, QuotaReport> reports = const {},
  List<String> extraModels = const [],
  String peerHost = 'MacBook.local',
  String serverBaseUrl = '',
  Brightness brightness = Brightness.light,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF00897B),
        brightness: brightness,
      ),
      home: Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) => ChatCanvasView(
            session: null,
            projects: const <ProjectWorkspace>[],
            selectedProject: null,
            availableAgents: const ['Coordinator'],
            availableModels: [
              ...extraModels,
              'claude-cli:claude-sonnet-5-5',
              'agy:gemini-4-argon-medium',
              'peer:claude-cli:claude-haiku-5-5-medium',
              'peer:agy:gemini-4-hydrogen-medium',
            ],
            modelLabels: const {
              'claude-cli:claude-sonnet-5-5': 'Claude Sonnet 5.5',
              'agy:gemini-4-argon-medium': 'Gemini 4 Argon (Medium)',
              'peer:claude-cli:claude-haiku-5-5-medium':
                  'Claude Haiku 5.5 (Medium)',
              'peer:agy:gemini-4-hydrogen-medium': 'Gemini 4 Hydrogen (Medium)',
            },
            quotaScope: quotaScopeFromModel(selectedModel),
            quotaModel: selectedModel,
            quotaReports: reports,
            selectedAgent: 'Coordinator',
            selectedModel: selectedModel,
            isNewConversationMode: true,
            isSending: false,
            activeStream: null,
            peerHost: peerHost,
            serverBaseUrl: serverBaseUrl,
            isPeerSession: false,
            onSelectProject: (_) {},
            onSelectAgent: (_) {},
            onSelectModel: (m) {
              setState(() => selectedModel = m);
              onSelected?.call(m);
            },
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
    ),
  );
  await tester.pump(const Duration(milliseconds: 300));
}

QuotaReport report(
  String provider,
  int? weekly, {
  int? fiveHour = 99,
  int? thirdParty,
}) => QuotaReport.fromJson(provider, {
  'groups': [
    {
      'displayName': provider == 'agy' ? 'Gemini Models' : provider,
      'buckets': [
        if (fiveHour != null) {'window': '5h', 'remainingPercent': fiveHour},
        if (weekly != null) {'window': 'weekly', 'remainingPercent': weekly},
      ],
    },
    if (thirdParty != null)
      {
        'displayName': 'Claude and GPT models',
        'buckets': [
          {'window': 'weekly', 'remainingPercent': thirdParty},
        ],
      },
  ],
});

Finder cli(String id) => find.byKey(Key('cli-option-$id'));

void main() {
  testWidgets('Tải quota khi mở menu, máy phụ chậm không chặn chọn CLI', (
    tester,
  ) async {
    final peer = Completer<http.Response>();
    var localRequests = 0;
    final client = MockClient((req) async {
      if (req.url.path == '/api/quota') {
        localRequests++;
        return http.Response(
          jsonEncode({
            'claude': {
              'groups': report(
                'claude',
                61,
              ).groups.map((g) => g.toJson()).toList(),
            },
          }),
          200,
        );
      }
      if (req.url.path == '/api/bridge/quota' &&
          req.url.queryParameters['provider'] == 'codex') {
        return peer.future;
      }
      return http.Response('{}', 503);
    });
    await http.runWithClient(() async {
      await pumpCanvas(
        tester,
        serverBaseUrl: 'http://test.local',
        extraModels: const ['peer:codex:gpt-5-high'],
      );
      await tester.tap(find.byKey(const Key('model-selector-button')));
      await tester.pumpAndSettle();
      expect(localRequests, 1);
      expect(
        find.descendant(of: cli('local:claude'), matching: find.text('61%')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: cli('peer:codex'), matching: find.text('…')),
        findsNWidgets(2),
      );
      await tester.tap(cli('local:agy'));
      await tester.pumpAndSettle();
      expect(find.text('Gemini 4 Argon'), findsOneWidget);
      await tester.pump(const Duration(seconds: 9));
      await tester.tap(find.byKey(const Key('model-menu-back')));
      await tester.pumpAndSettle();
      expect(localRequests, 1);
      expect(
        find.descendant(of: cli('peer:codex'), matching: find.text('—')),
        findsNWidgets(2),
      );
      peer.complete(http.Response('{}', 503));
      await tester.pumpAndSettle();
    }, () => client);
  });

  testWidgets(
    'Nửa trên tuần, nửa dưới 5h theo từng máy và giữ khoảng cách trên mobile',
    (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await pumpCanvas(
        tester,
        brightness: Brightness.dark,
        selectedModel: 'agy:claude-sonnet-medium',
        peerHost: 'Johns-Mac-Mini-654.local',
        extraModels: const [
          'agy:claude-sonnet-medium',
          'codex:gpt-5-high',
          'peer:codex:gpt-5-high',
        ],
        reports: {
          'claude': report('claude', 75, fiveHour: 10),
          'agy': report('agy', 92, fiveHour: 83, thirdParty: 34),
          'codex': report('codex', 12, fiveHour: 54),
          'peer:claude': report('claude', 0, fiveHour: 0),
          'peer:agy': report('agy', 100, fiveHour: null, thirdParty: 22),
          'peer:codex': report('codex', null, fiveHour: 40),
        },
      );
      await tester.tap(find.byKey(const Key('model-selector-button')));
      await tester.pumpAndSettle();
      expect(find.text('Quota còn lại'), findsOneWidget);
      Rect? previous;
      for (final entry in const <String, List<int?>>{
        'local:claude': [75, 10],
        'local:agy': [34, 83],
        'local:codex': [12, 54],
        'peer:claude': [0, 0],
        'peer:agy': [100, null],
        'peer:codex': [null, 40],
      }.entries) {
        final row = cli(entry.key);
        final rect = tester.getRect(row);
        expect(rect.height, closeTo(36, 0.01));
        if (previous != null) {
          expect(rect.top - previous.bottom, closeTo(5, 0.01));
        }
        previous = rect;
        final fills = find.descendant(
          of: find.descendant(
            of: row,
            matching: find.byType(AnimatedFractionallySizedBox),
          ),
          matching: find.byType(ColoredBox),
        );
        expect(fills, findsNWidgets(2));
        for (final (i, pct) in entry.value.indexed) {
          final window = i == 0 ? 'Tuần' : '5h';
          final label = find.descendant(of: row, matching: find.text(window));
          final line = find
              .ancestor(of: label, matching: find.byType(Row))
              .first;
          expect(
            find.descendant(
              of: line,
              matching: find.text(pct == null ? '—' : '$pct%'),
            ),
            findsOneWidget,
          );
          final fill = tester.getRect(fills.at(i));
          expect(fill.left, closeTo(rect.left, 0.01));
          expect(fill.top, closeTo(rect.top + i * rect.height / 2, 0.01));
          expect(fill.height, closeTo(rect.height / 2, 0.01));
          expect(fill.width, closeTo(rect.width * (pct ?? 0) / 100, 0.01));
          expect(tester.getCenter(label).dy, closeTo(fill.center.dy, 2));
        }
        if (entry.key == 'local:claude') {
          expect(
            tester.widget<ColoredBox>(fills.first).color,
            isNot(tester.widget<ColoredBox>(fills.last).color),
          );
        }
      }
      expect(
        find.descendant(
          of: cli('local:agy'),
          matching: find.byIcon(Icons.check_rounded),
        ),
        findsOneWidget,
      );
      tester.platformDispatcher.textScaleFactorTestValue = 1.4;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpAndSettle();
      expect(tester.getSize(cli('local:agy')).height, greaterThan(36));
      expect(tester.takeException(), isNull);
      await tester.tap(cli('peer:codex'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('model-step-peer:codex')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'chọn model 2 bậc: bậc 1 chọn CLI (Claude, Agy, Claude - host, Agy - host), bậc 2 chọn model và có thể quay lại',
    (tester) async {
      String? selectedModel;
      await pumpCanvas(tester, onSelected: (model) => selectedModel = model);

      // Mở menu: bậc 1 hiện đủ 4 CLI theo đúng thứ tự tên
      await tester.tap(find.text('Claude Sonnet 5.5'));
      await tester.pumpAndSettle();
      expect(find.text('Claude'), findsOneWidget);
      expect(find.text('Agy'), findsOneWidget);
      expect(find.text('Claude - MacBook.local'), findsOneWidget);
      expect(find.text('Agy - MacBook.local'), findsOneWidget);
      expect(find.text('Gemini 4 Hydrogen'), findsNothing);

      // Bấm chọn Agy -> bậc 2 chỉ hiện model của Agy máy chính
      await tester.tap(find.text('Agy'));
      await tester.pumpAndSettle();
      expect(find.text('Gemini 4 Argon'), findsOneWidget);
      expect(find.text('Gemini 4 Hydrogen'), findsNothing);

      // Bấm quay lại bậc 1 -> chọn Agy - MacBook.local
      await tester.tap(find.byKey(const Key('model-menu-back')));
      await tester.pumpAndSettle();
      expect(find.text('Agy - MacBook.local'), findsOneWidget);

      await tester.tap(find.text('Agy - MacBook.local'));
      await tester.pumpAndSettle();
      expect(find.text('Gemini 4 Hydrogen'), findsOneWidget);

      // Chọn model máy phụ -> đóng menu và cập nhật model đang chọn
      await tester.tap(find.text('Gemini 4 Hydrogen'));
      await tester.pumpAndSettle();
      expect(selectedModel, 'peer:agy:gemini-4-hydrogen-medium');
    },
  );
}
