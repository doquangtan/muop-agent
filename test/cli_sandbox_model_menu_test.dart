import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/model_groups.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_repository.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Quota giả theo (provider, tài khoản); ghi lại mọi lượt gọi để kiểm tra đường dẫn đúng tài khoản.
class _FakeQuotaRepo implements QuotaAccountRepository {
  _FakeQuotaRepo(this.handler);

  Future<QuotaReport?> Function(String provider, String accountId) handler;
  final calls = <({String provider, String accountId})>[];

  @override
  Stream<QuotaAccountUpdate> get accountUpdates => const Stream.empty();

  @override
  Future<QuotaSnapshot?> fetchAll(String address) async => null;

  @override
  Future<QuotaReport?> fetchProvider(String address, String provider) =>
      fetchProviderForAccount(address, provider, '');

  @override
  Future<QuotaReport?> fetchProviderForAccount(
    String address,
    String provider,
    String accountId,
  ) {
    calls.add((provider: provider, accountId: accountId));
    return handler(provider, accountId);
  }
}

QuotaReport _report(
  String provider, {
  required int weekly,
  required int fiveHour,
}) => QuotaReport.fromJson(provider, {
  'groups': [
    {
      'displayName': provider == kQuotaProviderCodex ? 'Codex' : 'Claude',
      'buckets': [
        {'window': '5h', 'remainingPercent': fiveHour},
        {'window': 'weekly', 'remainingPercent': weekly},
      ],
    },
  ],
});

const _claudeWork = AgySandboxModelSet(
  accountId: 'sb-claude1',
  label: 'Work',
  modelIds: [
    'claude-cli:claude-sonnet-5-5-low',
    'claude-cli:claude-sonnet-5-5-high',
    'claude-cli:claude-opus-5-5-medium',
  ],
);

const _codexDev = AgySandboxModelSet(
  accountId: 'sb-codex1',
  label: 'Dev',
  modelIds: ['codex:gpt-5-none', 'codex:gpt-5-medium', 'codex:gpt-5-xhigh'],
);

const _models = [
  'claude-cli:claude-sonnet-5-5-high',
  'agy:gemini-4-argon-medium',
  'codex:gpt-5-medium',
];

Future<void> _pumpCanvas(
  WidgetTester tester, {
  String selectedModel = 'claude-cli:claude-sonnet-5-5-high',
  ValueChanged<String>? onSelected,
  ValueChanged<String?>? onAccountChanged,
  String? accountId,
  List<AgySandboxModelSet> claude = const [],
  List<AgySandboxModelSet> codex = const [],
  bool isNewConversation = true,
  _FakeQuotaRepo? quotaRepo,
  Map<String, QuotaReport> quotaReports = const {},
  String serverBaseUrl = '',
  bool running = false,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF00897B),
        brightness: Brightness.dark,
      ),
      home: Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) => ChatCanvasView(
            session: null,
            projects: const <ProjectWorkspace>[],
            selectedProject: null,
            availableAgents: const ['Coordinator'],
            availableModels: _models,
            modelLabels: const {
              'claude-cli:claude-sonnet-5-5-high': 'Claude Sonnet 5.5',
              'agy:gemini-4-argon-medium': 'Gemini 4 Argon (Medium)',
              'codex:gpt-5-medium': 'GPT 5',
            },
            quotaScope: quotaScopeFromModel(selectedModel),
            quotaModel: selectedModel,
            quotaReports: quotaReports,
            quotaRepository: quotaRepo,
            selectedAgent: 'Coordinator',
            selectedModel: selectedModel,
            agyAccountId: accountId,
            claudeSandboxModels: claude,
            codexSandboxModels: codex,
            onAgyAccountChanged: onAccountChanged,
            connectEvents: const Stream.empty(),
            isNewConversationMode: isNewConversation,
            isSending: running,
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

Finder _cli(String id) => find.byKey(Key('cli-option-$id'));

Future<void> _openMenu(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('model-selector-button')));
  await tester.pumpAndSettle();
}

void main() {
  group('Helper id model có hậu tố tài khoản', () {
    test('splitModelAccount / qualifyModelAccount khớp server', () {
      expect(splitModelAccount('claude-cli:x-high@sb-1'), (
        base: 'claude-cli:x-high',
        accountId: 'sb-1',
      ));
      expect(splitModelAccount('codex:gpt-5-medium@sb-2').accountId, 'sb-2');
      expect(splitModelAccount('codex:gpt-5-medium').accountId, isNull);
      // `main` và hậu tố rỗng là tài khoản chính; id không có tiền tố provider giữ nguyên
      expect(splitModelAccount('codex:gpt-5@main'), (
        base: 'codex:gpt-5',
        accountId: null,
      ));
      expect(splitModelAccount('gpt-5@sb-2'), (
        base: 'gpt-5@sb-2',
        accountId: null,
      ));
      expect(
        qualifyModelAccount('claude-cli:x-high', 'sb-1'),
        'claude-cli:x-high@sb-1',
      );
      // Gắn lại thì thay hậu tố cũ, tài khoản chính thì bỏ hậu tố
      expect(
        qualifyModelAccount('claude-cli:x-high@sb-1', 'sb-2'),
        'claude-cli:x-high@sb-2',
      );
      expect(
        qualifyModelAccount('claude-cli:x-high@sb-1', ''),
        'claude-cli:x-high',
      );
      expect(
        qualifyModelAccount('claude-cli:x-high', 'main'),
        'claude-cli:x-high',
      );
      expect(qualifyModelAccount('sonnet', 'sb-1'), 'sonnet');
    });

    test('parseModelId và formatModelDisplay bỏ hậu tố tài khoản trước khi tách mức', () {
      final parsed = parseModelId('claude-cli:claude-sonnet-5-5-high@sb-1');
      expect(parsed.groupId, 'claude-cli:claude-sonnet-5-5');
      expect(parsed.effort, 'high');
      expect(
        formatModelDisplay(
          'codex:gpt-5-xhigh@sb-2',
          labels: const {'codex:gpt-5-xhigh': 'GPT 5 (XHigh)'},
        ),
        formatModelDisplay(
          'codex:gpt-5-xhigh',
          labels: const {'codex:gpt-5-xhigh': 'GPT 5 (XHigh)'},
        ),
      );
    });
  });

  group('Menu CLI có nhóm Claude · <tên> và Codex · <tên>', () {
    testWidgets(
      'nhóm sandbox nằm ngay sau Claude và Codex, nhãn đúng định dạng',
      (tester) async {
        await _pumpCanvas(
          tester,
          claude: const [_claudeWork],
          codex: const [_codexDev],
        );
        await _openMenu(tester);

        expect(find.text('Claude · Work'), findsOneWidget);
        expect(find.text('Codex · Dev'), findsOneWidget);
        expect(find.text('Work · Claude'), findsNothing);

        double y(String id) => tester.getTopLeft(_cli(id)).dy;
        expect(y('local:claude') < y('local:claude@sb-claude1'), isTrue);
        // Nhóm Claude sandbox đứng trước Agy, Codex sandbox đứng ngay sau Codex
        expect(y('local:claude@sb-claude1') < y('local:agy'), isTrue);
        expect(y('local:codex') < y('local:codex@sb-codex1'), isTrue);
      },
    );

    testWidgets(
      'chọn nhóm Claude sandbox: model sạch + tài khoản, mức suy nghĩ như tài khoản chính',
      (tester) async {
        String? picked;
        String? account = 'unset';
        await _pumpCanvas(
          tester,
          claude: const [_claudeWork],
          onSelected: (m) => picked = m,
          onAccountChanged: (id) => account = id,
        );
        await _openMenu(tester);
        await tester.tap(_cli('local:claude@sb-claude1'));
        await tester.pumpAndSettle();

        // Id nhóm có tiền tố tài khoản, không đụng nhóm cùng model của tài khoản chính
        const sonnet = Key(
          'model-option-sb-claude1|claude-cli:claude-sonnet-5-5',
        );
        expect(find.byKey(sonnet), findsOneWidget);
        expect(
          find.byKey(const Key('model-option-claude-cli:claude-sonnet-5-5')),
          findsNothing,
        );
        await tester.tap(find.byKey(sonnet));
        await tester.pumpAndSettle();

        // Giữ mức `high` đang chọn; hậu tố @tài khoản được gắn lúc gửi (dashboard), không nằm trong id chọn
        expect(picked, 'claude-cli:claude-sonnet-5-5-high');
        expect(account, 'sb-claude1');
      },
    );

    testWidgets(
      'đang ở tài khoản Claude sandbox: nhóm hiện tại đánh dấu, có nút mức suy nghĩ đủ các mức',
      (tester) async {
        await _pumpCanvas(
          tester,
          accountId: 'sb-claude1',
          claude: const [_claudeWork],
        );
        expect(
          find.byKey(const Key('model-effort-selector-button')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('model-effort-selector-button')));
        await tester.pumpAndSettle();
        expect(find.text('Low'), findsOneWidget);
        // `High` vừa là mức đang chọn trên chip vừa là mục trong menu
        expect(find.text('High'), findsWidgets);
        // Opus chỉ có `medium` nên không lẫn vào nhóm Sonnet
        expect(find.text('Medium'), findsNothing);
      },
    );

    testWidgets(
      'đang ở tài khoản Claude sandbox: CLI Claude · Work được đánh dấu hiện tại',
      (tester) async {
        await _pumpCanvas(
          tester,
          accountId: 'sb-claude1',
          claude: const [_claudeWork],
        );
        await _openMenu(tester);
        final marked = find.descendant(
          of: _cli('local:claude@sb-claude1'),
          matching: find.byIcon(Icons.check_rounded),
        );
        expect(marked, findsOneWidget);
        expect(
          find.descendant(
            of: _cli('local:claude'),
            matching: find.byIcon(Icons.check_rounded),
          ),
          findsNothing,
        );
      },
    );

    testWidgets('Codex sandbox dùng đủ mức suy luận của Codex (none…xhigh)', (
      tester,
    ) async {
      await _pumpCanvas(
        tester,
        selectedModel: 'codex:gpt-5-medium',
        accountId: 'sb-codex1',
        codex: const [_codexDev],
      );
      await tester.tap(find.byKey(const Key('model-effort-selector-button')));
      await tester.pumpAndSettle();
      expect(find.text('None'), findsOneWidget);
      expect(find.text('Medium'), findsWidgets);
      expect(find.text('XHigh'), findsOneWidget);
    });

    testWidgets('chọn lại nhóm tài khoản chính thì bỏ tài khoản sandbox', (
      tester,
    ) async {
      String? picked;
      String? account = 'unset';
      await _pumpCanvas(
        tester,
        accountId: 'sb-claude1',
        claude: const [_claudeWork],
        onSelected: (m) => picked = m,
        onAccountChanged: (id) => account = id,
      );
      await _openMenu(tester);
      await tester.tap(_cli('local:claude'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('model-option-claude-cli:claude-sonnet-5-5')),
      );
      await tester.pumpAndSettle();
      expect(picked, 'claude-cli:claude-sonnet-5-5-high');
      expect(account, isNull);
    });

    testWidgets(
      'chat đã có lượt vẫn chọn được nhóm sandbox (đi qua bàn giao liên tục), không khóa',
      (tester) async {
        String? account = 'unset';
        await _pumpCanvas(
          tester,
          selectedModel: 'codex:gpt-5-medium',
          codex: const [_codexDev],
          isNewConversation: false,
          onAccountChanged: (id) => account = id,
        );
        await _openMenu(tester);
        expect(
          find.byKey(const Key('cli-disabled-reason-local:codex@sb-codex1')),
          findsNothing,
        );
        await tester.tap(_cli('local:codex@sb-codex1'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('model-option-sb-codex1|codex:gpt-5')),
        );
        await tester.pumpAndSettle();
        expect(account, 'sb-codex1');
      },
    );

    testWidgets('không có tài khoản sandbox thì menu không có nhóm sandbox', (
      tester,
    ) async {
      await _pumpCanvas(tester);
      await _openMenu(tester);
      expect(_cli('local:claude'), findsOneWidget);
      expect(find.textContaining('Claude ·'), findsNothing);
      expect(find.textContaining('Codex ·'), findsNothing);
    });

    testWidgets(
      'không có picker tài khoản trong composer (chat mới và chat có sẵn)',
      (tester) async {
        await _pumpCanvas(
          tester,
          accountId: 'sb-claude1',
          claude: const [_claudeWork],
        );
        expect(find.byKey(const Key('agy-account-picker')), findsNothing);
        await _pumpCanvas(
          tester,
          accountId: 'sb-claude1',
          claude: const [_claudeWork],
          isNewConversation: false,
        );
        expect(find.byKey(const Key('agy-account-picker')), findsNothing);
      },
    );
  });

  group('Quota theo tài khoản trên thẻ và thanh đầu chat', () {
    testWidgets(
      'thẻ hiện quota đúng từng tài khoản Claude/Codex, tải mới khi mở thẻ',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final repo = _FakeQuotaRepo((provider, accountId) async {
          return switch ((provider, accountId)) {
            ('claude', 'sb-claude1') => _report(
              provider,
              weekly: 61,
              fiveHour: 33,
            ),
            ('codex', 'sb-codex1') => _report(
              provider,
              weekly: 77,
              fiveHour: 55,
            ),
            _ => null,
          };
        });
        await _pumpCanvas(
          tester,
          claude: const [_claudeWork],
          codex: const [_codexDev],
          quotaRepo: repo,
          serverBaseUrl: 'http://test.local',
        );
        await _openMenu(tester);

        expect(
          repo.calls,
          containsAll([
            (provider: 'claude', accountId: 'sb-claude1'),
            (provider: 'codex', accountId: 'sb-codex1'),
          ]),
        );
        expect(find.text('61%'), findsOneWidget);
        expect(find.text('33%'), findsOneWidget);
        expect(find.text('77%'), findsOneWidget);
        expect(find.text('55%'), findsOneWidget);
      },
    );

    testWidgets(
      'thanh đầu chat dùng quota của đúng tài khoản Claude sandbox, không dùng số Main',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final repo = _FakeQuotaRepo(
          (provider, accountId) async =>
              _report(provider, weekly: 42, fiveHour: 15),
        );
        await _pumpCanvas(
          tester,
          accountId: 'sb-claude1',
          claude: const [_claudeWork],
          quotaRepo: repo,
          quotaReports: {'claude': _report('claude', weekly: 91, fiveHour: 88)},
          serverBaseUrl: 'http://test.local',
        );
        expect(find.text('42%'), findsOneWidget);
        expect(find.text('15%'), findsOneWidget);
        expect(find.text('91%'), findsNothing);
        expect(repo.calls, [(provider: 'claude', accountId: 'sb-claude1')]);

        // Không polling bằng Timer
        await tester.pump(const Duration(seconds: 30));
        expect(repo.calls.length, 1);
      },
    );

    testWidgets(
      'mở thẻ: thanh đầu chat và thẻ khớp số mới, số cũ giữ nguyên khi đang tải',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        var weekly = 42;
        Completer<QuotaReport?>? pending;
        final repo = _FakeQuotaRepo((provider, accountId) {
          final waiting = pending;
          if (waiting != null) return waiting.future;
          return Future.value(_report(provider, weekly: weekly, fiveHour: 15));
        });
        await _pumpCanvas(
          tester,
          accountId: 'sb-claude1',
          claude: const [_claudeWork],
          quotaRepo: repo,
          serverBaseUrl: 'http://test.local',
        );
        expect(find.text('42%'), findsOneWidget);

        // Quota đổi nhưng máy chủ chưa trả: thanh và thẻ vẫn hiện số cũ (không nháy "đang tải")
        final gate = Completer<QuotaReport?>();
        pending = gate;
        final before = repo.calls.length;
        await tester.tap(find.byKey(const Key('model-selector-button')));
        await tester.pump(const Duration(milliseconds: 300));
        expect(repo.calls.length, greaterThan(before));
        expect(find.text('42%'), findsWidgets);
        expect(
          find.descendant(
            of: _cli('local:claude@sb-claude1'),
            matching: find.text('…'),
          ),
          findsNothing,
        );

        // Máy chủ trả số mới: thanh đầu chat và thẻ cùng đổi
        weekly = 7;
        gate.complete(_report('claude', weekly: 7, fiveHour: 15));
        pending = null;
        await tester.pumpAndSettle();
        expect(find.text('42%'), findsNothing);
        expect(find.text('7%'), findsWidgets);
      },
    );

    testWidgets(
      'lượt kết thúc thì tải lại quota tài khoản sandbox (turnJustEnded)',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        var weekly = 42;
        final repo = _FakeQuotaRepo(
          (provider, _) async =>
              _report(provider, weekly: weekly, fiveHour: 15),
        );
        // Chat có sẵn đang chạy một lượt
        await _pumpCanvas(
          tester,
          selectedModel: 'codex:gpt-5-medium',
          accountId: 'sb-codex1',
          codex: const [_codexDev],
          quotaRepo: repo,
          serverBaseUrl: 'http://test.local',
          isNewConversation: false,
          running: true,
        );
        expect(find.text('42%'), findsOneWidget);
        final before = repo.calls.length;

        weekly = 30;
        await _pumpCanvas(
          tester,
          selectedModel: 'codex:gpt-5-medium',
          accountId: 'sb-codex1',
          codex: const [_codexDev],
          quotaRepo: repo,
          serverBaseUrl: 'http://test.local',
          isNewConversation: false,
          running: false,
        );
        await tester.pumpAndSettle();
        expect(repo.calls.length, greaterThan(before));
        expect(repo.calls.last, (provider: 'codex', accountId: 'sb-codex1'));
        expect(find.text('30%'), findsOneWidget);
      },
    );

    testWidgets('bảng chi tiết quota ghi đúng tài khoản: "Claude · Work"', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final repo = _FakeQuotaRepo(
        (provider, _) async => _report(provider, weekly: 42, fiveHour: 15),
      );
      await _pumpCanvas(
        tester,
        accountId: 'sb-claude1',
        claude: const [_claudeWork],
        quotaRepo: repo,
        serverBaseUrl: 'http://test.local',
      );
      await tester.tap(find.text('42%'));
      await tester.pumpAndSettle();
      expect(find.text('Quota & Limits'), findsOneWidget);
      expect(find.text('Claude · Work'), findsOneWidget);
      // Bảng chỉ có quota của tài khoản đó, không kèm số của Main
      expect(find.text('Claude Code CLI'), findsNothing);
    });

    testWidgets('lỗi quota sandbox hiện lý do, không giả số Main', (
      tester,
    ) async {
      final repo = _FakeQuotaRepo(
        (provider, _) async => throw Exception('boom'),
      );
      await _pumpCanvas(
        tester,
        accountId: 'sb-claude1',
        claude: const [_claudeWork],
        quotaRepo: repo,
        quotaReports: {'claude': _report('claude', weekly: 91, fiveHour: 88)},
        serverBaseUrl: 'http://test.local',
      );
      expect(find.text('Quota —'), findsOneWidget);
      expect(
        find.byTooltip('Không đọc được quota tài khoản sandbox'),
        findsOneWidget,
      );
      expect(find.textContaining('91%'), findsNothing);
    });
  });
}
