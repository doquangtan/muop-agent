import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/ai_brand.dart';
import 'package:muop_agent/core/widgets/ai_brand_icon.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/chat/presentation/quota_detail_sheet.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

Future<void> pumpCanvas(
  WidgetTester tester, {
  String selectedModel = 'claude-cli:claude-sonnet-5-5',
  ValueChanged<String>? onSelected,
  Map<String, QuotaReport> reports = const {},
  List<String> extraModels = const [],
  String serverBaseUrl = '',
  Brightness brightness = Brightness.light,
  List<AgySandboxModelSet> agySandboxModels = const [],
  String? agyAccountId,
  ValueChanged<String?>? onAccountChanged,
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
            ],
            modelLabels: const {
              'claude-cli:claude-sonnet-5-5': 'Claude Sonnet 5.5',
              'agy:gemini-4-argon-medium': 'Gemini 4 Argon (Medium)',
            },
            quotaScope: quotaScopeFromModel(selectedModel),
            quotaModel: selectedModel,
            quotaReports: reports,
            selectedAgent: 'Coordinator',
            selectedModel: selectedModel,
            agyAccountId: agyAccountId,
            agySandboxModels: agySandboxModels,
            onAgyAccountChanged: onAccountChanged,
            isNewConversationMode: true,
            isSending: false,
            activeStream: null,
            serverBaseUrl: serverBaseUrl,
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
  String weeklyReset = '',
  String fiveHourReset = '',
}) => QuotaReport.fromJson(provider, {
  'groups': [
    {
      'displayName': provider == 'agy' ? 'Gemini Models' : provider,
      'buckets': [
        if (fiveHour != null)
          {
            'window': '5h',
            'remainingPercent': fiveHour,
            'resetTime': fiveHourReset,
          },
        if (weekly != null)
          {
            'window': 'weekly',
            'remainingPercent': weekly,
            'resetTime': weeklyReset,
          },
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
  testWidgets('Tải quota một lần khi mở menu, đổi bậc không tải lại', (
    tester,
  ) async {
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
      return http.Response('{}', 503);
    });
    await http.runWithClient(() async {
      await pumpCanvas(
        tester,
        serverBaseUrl: 'http://test.local',
      );
      await tester.tap(find.byKey(const Key('model-selector-button')));
      await tester.pumpAndSettle();
      expect(localRequests, 1);
      expect(
        find.descendant(of: cli('local:claude'), matching: find.text('61%')),
        findsOneWidget,
      );
      await tester.tap(cli('local:agy'));
      await tester.pumpAndSettle();
      expect(find.text('Gemini 4 Argon'), findsOneWidget);
      await tester.pump(const Duration(seconds: 9));
      await tester.tap(find.byKey(const Key('model-menu-back')));
      await tester.pumpAndSettle();
      expect(localRequests, 1);
    }, () => client);
  });

  testWidgets('Hai vòng quota có giờ reset theo từng provider trong menu mobile', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final now = DateTime.now();
    final weeklyReset = DateTime(
      now.year,
      now.month,
      now.day + 5,
      12,
      30,
    ).toIso8601String();
    final fiveHourReset = now.add(const Duration(hours: 4)).toIso8601String();
    await pumpCanvas(
      tester,
      brightness: Brightness.dark,
      selectedModel: 'agy:claude-sonnet-medium',
      extraModels: const [
        'agy:claude-sonnet-medium',
        'codex:gpt-5-high',
      ],
      reports: {
        'claude': report(
          'claude',
          75,
          fiveHour: 10,
          weeklyReset: weeklyReset,
          fiveHourReset: fiveHourReset,
        ),
        'agy': report('agy', 92, fiveHour: 83, thirdParty: 34),
        'codex': report('codex', 12, fiveHour: 54),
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
    }.entries) {
      final row = cli(entry.key);
      final rect = tester.getRect(row);
      if (entry.key != 'local:claude') {
        expect(rect.height, closeTo(36, 0.01));
      }
      if (previous != null) {
        expect(rect.top - previous.bottom, closeTo(5, 0.01));
      }
      previous = rect;
      expect(tester.widget<Material>(row).type, MaterialType.transparency);
      final rings = find.descendant(
        of: row,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is CustomPaint &&
              '${widget.painter.runtimeType}' == '_QuotaRingPainter',
        ),
      );
      expect(rings, findsNWidgets(2));
      for (final (i, pct) in entry.value.indexed) {
        final ring = rings.at(i);
        final value = find.descendant(
          of: ring,
          matching: find.text(pct == null ? '—' : '$pct%'),
        );
        expect(value, findsOneWidget);
        expect(tester.getSize(ring), const Size.square(24));
        expect(
          (tester.getCenter(value) - tester.getCenter(ring)).distance,
          lessThan(0.01),
        );
        expect(
          find.descendant(of: row, matching: find.text(i == 0 ? 'Tuần' : '5h')),
          findsOneWidget,
        );
      }
      expect(
        tester.getCenter(rings.first).dx,
        lessThan(tester.getCenter(rings.last).dx),
      );
    }
    for (final raw in [weeklyReset, fiveHourReset]) {
      expect(
        find.descendant(
          of: cli('local:claude'),
          matching: find.text(formatQuotaResetCompact(raw)!),
        ),
        findsOneWidget,
      );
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
    expect(
      tester.getSize(cli('local:claude')).height,
      greaterThanOrEqualTo(36),
    );
    expect(tester.takeException(), isNull);
    await tester.tap(cli('local:codex'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('model-step-local:codex')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'chọn model 2 bậc: bậc 1 chọn CLI (Claude, Agy), bậc 2 chọn model và có thể quay lại',
    (tester) async {
      String? selectedModel;
      await pumpCanvas(tester, onSelected: (model) => selectedModel = model);

      // Mở menu: bậc 1 hiện đủ các CLI theo đúng thứ tự tên
      await tester.tap(find.text('Claude Sonnet 5.5'));
      await tester.pumpAndSettle();
      expect(find.text('Claude'), findsOneWidget);
      expect(find.text('Agy'), findsOneWidget);
      expect(find.text('Gemini 4 Argon'), findsNothing);

      // Bấm chọn Agy -> bậc 2 hiện model của Agy
      await tester.tap(find.text('Agy'));
      await tester.pumpAndSettle();
      expect(find.text('Gemini 4 Argon'), findsOneWidget);

      // Bấm quay lại bậc 1
      await tester.tap(find.byKey(const Key('model-menu-back')));
      await tester.pumpAndSettle();
      expect(find.text('Agy'), findsOneWidget);

      await tester.tap(find.text('Agy'));
      await tester.pumpAndSettle();

      // Chọn model -> đóng menu và cập nhật model đang chọn
      await tester.tap(find.text('Gemini 4 Argon'));
      await tester.pumpAndSettle();
      expect(selectedModel, 'agy:gemini-4-argon-medium');
    },
  );

  // Đặt cuối file: mở menu với serverBaseUrl rỗng làm nóng bộ nhớ đệm quota dùng chung giữa các test.
  testWidgets(
    'Menu chọn CLI: mỗi hàng có icon và màu của hãng, bước model giữ màu hãng',
    (tester) async {
      await pumpCanvas(tester);
      await tester.tap(find.byKey(const Key('model-selector-button')));
      await tester.pumpAndSettle();
      for (final entry in {
        'local:claude': AiBrand.claude,
        'local:agy': AiBrand.antigravity,
      }.entries) {
        final icon = find.descendant(
          of: cli(entry.key),
          matching: find.byType(AiBrandIcon),
        );
        expect(icon, findsOneWidget, reason: entry.key);
        expect(tester.widget<AiBrandIcon>(icon).brand, entry.value);
      }
      // Bước model của Antigravity: header và từng model dùng icon của hãng
      await tester.tap(cli('local:agy'));
      await tester.pumpAndSettle();
      final icons = find.descendant(
        of: find.byKey(const ValueKey('model-step-local:agy')),
        matching: find.byType(AiBrandIcon),
      );
      expect(icons, findsWidgets);
      for (final w in tester.widgetList<AiBrandIcon>(icons)) {
        expect(w.brand, AiBrand.antigravity);
      }
      expect(tester.takeException(), isNull);
    },
  );
}
