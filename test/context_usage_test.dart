import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/context_usage/data/context_usage_repository.dart';
import 'package:muop_agent/features/context_usage/domain/context_usage.dart';
import 'package:muop_agent/features/context_usage/presentation/context_usage_panel.dart';
import 'package:muop_agent/features/context_usage/presentation/context_usage_screen.dart';
import 'package:muop_agent/features/context_usage/presentation/context_usage_view.dart';

Map<String, dynamic> _json({bool estimated = false}) => {
  'ok': true,
  'error': '',
  'conversationId': 'c1',
  'provider': estimated ? 'agy' : 'claude-cli',
  'model': 'claude-haiku-5-5',
  'estimated': estimated,
  'sourceNote': estimated
      ? 'Chỉ tổng token là số đo thật của provider.'
      : 'Số liệu do Claude Code CLI đếm.',
  'totalTokens': 202550,
  'maxTokens': 1000000,
  'percentage': 20.255,
  'autoCompactThreshold': 967000,
  'categories': [
    {
      'id': 'system_prompt',
      'name': 'System prompt',
      'tokens': 3703,
      'kind': 'used',
    },
    {'id': 'skills', 'name': 'Skills', 'tokens': 6530, 'kind': 'used'},
    {'id': 'messages', 'name': 'Messages', 'tokens': 188901, 'kind': 'used'},
    {
      'id': 'mcp_tools_deferred',
      'name': 'MCP tools (deferred)',
      'tokens': 13113,
      'kind': 'deferred',
    },
    {
      'id': 'autocompact_buffer',
      'name': 'Autocompact buffer',
      'tokens': 33000,
      'kind': 'buffer',
    },
    {
      'id': 'free_space',
      'name': 'Free space',
      'tokens': 764450,
      'kind': 'free',
    },
  ],
  'messages': {
    'userTokens': 15,
    'assistantTokens': 2006,
    'thinkingTokens': 0,
    'toolCallTokens': 521,
    'toolResultTokens': 7263,
    'attachmentTokens': 102602,
    'otherTokens': 76494,
    'tools': [
      {'name': 'Bash', 'callTokens': 521, 'resultTokens': 7263},
    ],
    'attachments': [],
  },
  'sections': [
    {
      'id': 'skills',
      'title': 'Skills',
      'totalTokens': 262,
      'items': [
        {
          'name': 'loop',
          'detail': 'built-in',
          'tokens': 115,
          'deferred': false,
        },
        {
          'name': 'archify',
          'detail': 'userSettings',
          'tokens': 147,
          'deferred': false,
        },
      ],
    },
    {
      'id': 'mcp_tools',
      'title': 'MCP tools',
      'totalTokens': 99,
      'items': [
        {'name': 'mcp__x__a', 'detail': 'x', 'tokens': 99, 'deferred': true},
      ],
    },
  ],
  'fetchedAt': '2026-12-24T00:00:00Z',
};

class _FakeRepo implements ContextUsageRepository {
  _FakeRepo(this.reply);

  Future<ContextUsage> Function(String id, bool refresh) reply;
  final calls = <(String, bool)>[];

  @override
  Future<ContextUsage> fetch({
    required String address,
    required String conversationId,
    bool refresh = false,
  }) {
    calls.add((conversationId, refresh));
    return reply(conversationId, refresh);
  }
}

Widget _host(
  Widget child, {
  Size size = const Size(400, 800),
  bool disableAnimations = false,
}) {
  return MaterialApp(
    theme: buildAppTheme(
      seedColor: const Color(0xFF4C8DFF),
      brightness: Brightness.dark,
    ),
    home: MediaQuery(
      data: MediaQueryData(size: size, disableAnimations: disableAnimations),
      child: Scaffold(
        body: SizedBox(width: size.width, height: size.height, child: child),
      ),
    ),
  );
}

Future<void> _scrollToFootnote(WidgetTester tester) async {
  await tester.scrollUntilVisible(
    find.byKey(const Key('context-usage-footnote')),
    300,
    scrollable: find.byType(Scrollable).first,
  );
}

void main() {
  test('formatContextTokens gọn theo K và M', () {
    expect(formatContextTokens(842), '842');
    expect(formatContextTokens(12400), '12,4K');
    expect(formatContextTokens(1000), '1K');
    expect(formatContextTokens(1200000), '1,2M');
    expect(formatContextTokens(1000000), '1M');
  });

  test('ContextUsage.fromJson đọc nhóm, tin nhắn và chi tiết', () {
    final u = ContextUsage.fromJson(_json());
    expect(u.ok, isTrue);
    expect(u.totalTokens, 202550);
    expect(u.categories.where((c) => c.isUsed), hasLength(3));
    expect(u.categories.where((c) => c.isDeferred), hasLength(1));
    expect(u.messages!.tools.single.total, 7784);
    expect(u.sections[1].items.single.deferred, isTrue);
    expect(u.autoCompactThreshold, 967000);
    expect(ContextUsage.fromJson(const {}).ok, isFalse);
  });

  testWidgets('đang tải rồi hiện tổng token, nhóm và chân trang', (
    tester,
  ) async {
    final completer = Completer<ContextUsage>();
    final repo = _FakeRepo((_, _) => completer.future);
    await tester.pumpWidget(
      _host(
        ContextUsageView(
          serverAddress: 'x',
          conversationId: 'c1',
          repository: repo,
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const Key('context-usage-loading')), findsOneWidget);
    expect(find.textContaining('Đang đếm token'), findsOneWidget);

    completer.complete(ContextUsage.fromJson(_json()));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('context-usage-data')), findsOneWidget);
    expect(find.text('202,6K / 1M token · 20,3%'), findsOneWidget);
    expect(
      find.byKey(const Key('context-category-system_prompt')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('context-category-messages')), findsOneWidget);
    expect(find.byKey(const Key('context-deferred-heading')), findsOneWidget);
    expect(find.byKey(const Key('context-usage-bar')), findsOneWidget);
    expect(find.byKey(const Key('context-messages-block')), findsOneWidget);
    await _scrollToFootnote(tester);
    expect(
      find.textContaining('Tự nén ngữ cảnh khi đạt 967K token'),
      findsOneWidget,
    );
    expect(repo.calls, [('c1', false)]);
  });

  testWidgets(
    'mở một nhóm chi tiết thì thấy từng mục, mục lớn nhất đứng trước',
    (tester) async {
      final repo = _FakeRepo((_, _) async => ContextUsage.fromJson(_json()));
      await tester.pumpWidget(
        _host(
          ContextUsageView(
            serverAddress: 'x',
            conversationId: 'c1',
            repository: repo,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final tile = find.byKey(const Key('context-section-skills'));
      await tester.scrollUntilVisible(
        tile,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(find.text('archify'), findsOneWidget);
      expect(find.text('loop'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('archify')).dy <
            tester.getTopLeft(find.text('loop')).dy,
        isTrue,
      );
    },
  );

  testWidgets('dữ liệu ước tính ghi rõ trên đầu và chân trang', (tester) async {
    final repo = _FakeRepo(
      (_, _) async => ContextUsage.fromJson(_json(estimated: true)),
    );
    await tester.pumpWidget(
      _host(
        ContextUsageView(
          serverAddress: 'x',
          conversationId: 'c1',
          repository: repo,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('ước tính thành phần'), findsOneWidget);
    expect(find.textContaining('Tin nhắn (ước tính)'), findsOneWidget);
    await _scrollToFootnote(tester);
    expect(find.textContaining('Chỉ tổng token là số đo thật'), findsOneWidget);
  });

  testWidgets('lỗi hiện thông báo và thử lại thành công', (tester) async {
    Completer<ContextUsage>? retry;
    final repo = _FakeRepo((id, refresh) {
      if (!refresh) {
        return Future.value(
          ContextUsage.failure(id, 'Không kết nối được máy chủ'),
        );
      }
      retry = Completer<ContextUsage>();
      return retry!.future;
    });
    await tester.pumpWidget(
      _host(
        ContextUsageView(
          serverAddress: 'x',
          conversationId: 'c1',
          repository: repo,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('context-usage-error')), findsOneWidget);
    expect(find.text('Không kết nối được máy chủ'), findsOneWidget);

    await tester.tap(find.byKey(const Key('context-usage-retry')));
    await tester.pump();
    // Bấm xong có phản hồi ngay: nhãn bận, nút khóa, vẫn là màn lỗi cho tới khi máy chủ trả lời
    expect(find.text('Đang thử lại…'), findsOneWidget);
    expect(find.byKey(const Key('context-usage-error')), findsOneWidget);
    expect(
      tester
          .widget<OutlinedButton>(find.byKey(const Key('context-usage-retry')))
          .onPressed,
      isNull,
    );
    retry!.complete(ContextUsage.fromJson(_json()));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('context-usage-data')), findsOneWidget);
    expect(repo.calls.last, ('c1', true));
  });

  testWidgets(
    'làm mới giữ dữ liệu cũ, hiện "Đang làm mới…" rồi đổi khi máy chủ trả lời',
    (tester) async {
      var total = 1000;
      Completer<ContextUsage>? pending;
      final repo = _FakeRepo((id, refresh) {
        if (!refresh) {
          return Future.value(
            ContextUsage.fromJson({
              ..._json(),
              'totalTokens': total,
              'maxTokens': 2000,
              'percentage': 50.0,
            }),
          );
        }
        pending = Completer<ContextUsage>();
        return pending!.future;
      });
      await tester.pumpWidget(
        _host(
          ContextUsageView(
            serverAddress: 'x',
            conversationId: 'c1',
            repository: repo,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('1K / 2K token'), findsOneWidget);

      await tester.tap(find.byKey(const Key('context-usage-refresh')));
      await tester.pump();
      expect(find.byKey(const Key('context-usage-refreshing')), findsOneWidget);
      expect(find.byKey(const Key('context-usage-refresh')), findsNothing);
      // Chưa có trả lời: số cũ vẫn còn, không cập nhật lạc quan
      expect(find.textContaining('1K / 2K token'), findsOneWidget);

      total = 1500;
      pending!.complete(
        ContextUsage.fromJson({
          ..._json(),
          'totalTokens': total,
          'maxTokens': 2000,
          'percentage': 75.0,
        }),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('1,5K / 2K token'), findsOneWidget);
      expect(find.byKey(const Key('context-usage-refreshing')), findsNothing);
    },
  );

  testWidgets(
    'đổi conversation tải lại; refreshKey đổi thì tải ngầm; kết quả cũ bị bỏ',
    (tester) async {
      final slow = Completer<ContextUsage>();
      final repo = _FakeRepo((id, _) {
        if (id == 'slow') return slow.future;
        return Future.value(
          ContextUsage.fromJson({..._json(), 'conversationId': id}),
        );
      });
      Widget build(String id, Object? key) => _host(
        ContextUsageView(
          serverAddress: 'x',
          conversationId: id,
          refreshKey: key,
          repository: repo,
        ),
      );
      await tester.pumpWidget(build('slow', null));
      await tester.pump();
      await tester.pumpWidget(build('c2', 'k1'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('context-usage-data')), findsOneWidget);
      // Kết quả của conversation cũ về muộn không ghi đè
      slow.complete(ContextUsage.failure('slow', 'muộn'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('context-usage-data')), findsOneWidget);
      expect(find.text('muộn'), findsNothing);

      await tester.pumpWidget(build('c2', 'k2'));
      await tester.pumpAndSettle();
      expect(repo.calls.last, ('c2', true));
      // refreshKey null (lượt đang chạy) không tải lại
      final before = repo.calls.length;
      await tester.pumpWidget(build('c2', null));
      await tester.pumpAndSettle();
      expect(repo.calls.length, before);
    },
  );

  testWidgets('chưa có conversation hoặc có lý do thì không gọi máy chủ', (
    tester,
  ) async {
    final repo = _FakeRepo((id, _) async => ContextUsage.fromJson(_json()));
    await tester.pumpWidget(
      _host(
        ContextUsageView(
          serverAddress: 'x',
          conversationId: null,
          repository: repo,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('context-usage-empty')), findsOneWidget);
    expect(find.textContaining('Chưa có conversation để đo'), findsOneWidget);

    await tester.pumpWidget(
      _host(
        ContextUsageView(
          serverAddress: 'x',
          conversationId: 'c1',
          unavailableReason: 'Máy phụ chưa hỗ trợ',
          repository: repo,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Máy phụ chưa hỗ trợ'), findsOneWidget);
    expect(repo.calls, isEmpty);
  });

  testWidgets(
    'cột bên phải: đóng thì không dựng, mở thì tải, nút đóng báo ra ngoài',
    (tester) async {
      final repo = _FakeRepo((id, _) async => ContextUsage.fromJson(_json()));
      var closed = 0;
      Widget build(bool open) => _host(
        Row(
          children: [
            const Expanded(child: SizedBox.expand()),
            ContextUsageSlot(
              open: open,
              serverAddress: 'x',
              conversationId: 'c1',
              repository: repo,
              onClose: () => closed++,
            ),
          ],
        ),
        size: const Size(1000, 700),
      );
      await tester.pumpWidget(build(false));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('context-usage-panel')), findsNothing);
      expect(repo.calls, isEmpty);

      await tester.pumpWidget(build(true));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('context-usage-panel')), findsOneWidget);
      expect(
        tester.getSize(find.byKey(const Key('context-usage-panel'))).width,
        kContextPanelWidth,
      );
      expect(repo.calls, hasLength(1));

      await tester.tap(find.byKey(const Key('context-usage-close')));
      expect(closed, 1);

      // Đóng lại: thu về 0 rồi gỡ khỏi cây
      await tester.pumpWidget(build(false));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('context-usage-panel')), findsNothing);
    },
  );

  for (final size in const [Size(360, 640), Size(320, 568)]) {
    testWidgets(
      'màn hình mobile ${size.width.toInt()}x${size.height.toInt()} không tràn',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final repo = _FakeRepo((_, _) async => ContextUsage.fromJson(_json()));
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(
              seedColor: const Color(0xFF4C8DFF),
              brightness: Brightness.dark,
            ),
            home: ContextUsageScreen(
              serverAddress: 'x',
              conversationId: 'c1',
              repository: repo,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Cửa sổ ngữ cảnh'), findsOneWidget);
        expect(find.byKey(const Key('context-usage-data')), findsOneWidget);
        expect(tester.takeException(), isNull);
        // Cuộn hết danh sách và mở một nhóm: vẫn không tràn
        await tester.drag(
          find.byKey(const Key('context-usage-data')),
          const Offset(0, -2000),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('context-section-mcp_tools')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );
  }

  group('khối nguồn chiếm token và gợi ý', () {
    Map<String, dynamic> richJson({
      int extraSources = 0,
      List<Map<String, dynamic>>? hints,
      bool includeRendered = true,
    }) {
      final sources = <Map<String, dynamic>>[
        {
          'id': 'instructions_agents_md',
          'group': 'instructions',
          'label': 'AGENTS.md',
          'path': '/home/john/Documents/muop-ecosystem/muop-agent/AGENTS.md',
          'bytes': 387147,
          'tokens': 84498,
          'percent': 41.57,
          'estimated': true,
          'deferred': false,
          'note': '',
        },
        if (includeRendered)
          {
            'id': 'instructions_rendered',
            'group': 'instructions',
            'label': 'Bản render hướng dẫn project',
            'path': '',
            'bytes': 0,
            'tokens': 76494,
            'percent': 37.76,
            'estimated': false,
            'deferred': false,
            'note':
                'Bản render AGENTS.md trong tin nhắn bị CLI đếm trùng với file gốc.',
          },
        {
          'id': 'memory_tiny',
          'group': 'memory',
          'label': 'MEMORY.md',
          'path': '/home/john/.claude/projects/muop/memory/MEMORY.md',
          'bytes': 512,
          'tokens': 120,
          'percent': 0.05,
          'estimated': false,
          'deferred': false,
          'note': '',
        },
        {
          'id': 'mcp_deferred_item',
          'group': 'mcp',
          'label': 'MCP tools (chờ nạp)',
          'path': '',
          'bytes': 0,
          'tokens': 13113,
          'percent': 6.45,
          'estimated': false,
          'deferred': true,
          'note': 'Chưa nạp',
        },
        for (var i = 0; i < extraSources; i++)
          {
            'id': 'extra_$i',
            'group': i.isEven ? 'skill' : 'attachment',
            'label': 'Tệp nguồn phụ #$i',
            'path': '/workspace/docs/nested/sub/source_file_$i.md',
            'bytes': 4096 * (i + 1),
            'tokens': 5000 - i * 100,
            'percent': 1.5,
            'estimated': false,
            'deferred': false,
            'note': '',
          },
      ];
      return {
        ..._json(),
        'sources': sources,
        'hints':
            hints ??
            [
              {
                'severity': 'warn',
                'sourceId': 'instructions_agents_md',
                'title': 'AGENTS.md chiếm 41,6% cửa sổ',
                'detail': 'Nên tách bớt tài liệu ít dùng sang file riêng.',
              },
              {
                'severity': 'info',
                'sourceId': '',
                'title': 'Có thể bật tự nén sớm hơn',
                'detail': 'Giữ ngữ cảnh gọn giúp phản hồi nhanh hơn.',
              },
            ],
      };
    }

    testWidgets(
      'hiện khối nguồn AGENTS.md đủ nhãn, tooltip đường dẫn, <0,1%, bỏ deferred và đổi nhãn Messages',
      (tester) async {
        final repo = _FakeRepo((_, _) async => ContextUsage.fromJson(richJson()));
        await tester.pumpWidget(
          _host(
            ContextUsageView(
              serverAddress: 'x',
              conversationId: 'c1',
              repository: repo,
            ),
            size: const Size(340, 800),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('context-hints')), findsOneWidget);
        expect(find.byKey(const Key('context-sources-block')), findsOneWidget);
        expect(find.text('Nguồn chiếm nhiều token nhất'), findsOneWidget);

        // Khối nguồn nằm sau thanh xếp chồng và trước danh sách nhóm
        expect(
          tester.getTopLeft(find.byKey(const Key('context-usage-bar'))).dy <
              tester.getTopLeft(find.byKey(const Key('context-hints'))).dy,
          isTrue,
        );
        expect(
          tester.getTopLeft(find.byKey(const Key('context-hints'))).dy <
              tester
                  .getTopLeft(find.byKey(const Key('context-sources-block')))
                  .dy,
          isTrue,
        );
        final firstCategory = find.byKey(
          const Key('context-category-system_prompt'),
        );
        await tester.scrollUntilVisible(
          firstCategory,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        expect(
          tester
                  .getBottomLeft(find.byKey(const Key('context-sources-block')))
                  .dy <=
              tester.getTopLeft(firstCategory).dy,
          isTrue,
        );
        // Cuộn về lại đỉnh để kiểm tra các phần tử đầu danh sách
        await tester.drag(
          find.byKey(const Key('context-usage-data')),
          const Offset(0, 1000),
        );
        await tester.pumpAndSettle();

        // Dòng AGENTS.md
        final agentsRow = find.byKey(
          const Key('context-source-instructions_agents_md'),
        );
        expect(agentsRow, findsOneWidget);
        expect(
          find.descendant(of: agentsRow, matching: find.text('AGENTS.md')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: agentsRow, matching: find.text('~84,5K')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: agentsRow, matching: find.text('41,6%')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: agentsRow, matching: find.text('378,1 KB')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: agentsRow,
            matching: find.text('Hướng dẫn project'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: agentsRow,
            matching: find.text('…/muop-agent/AGENTS.md'),
          ),
          findsOneWidget,
        );
        final pathTooltip = tester.widget<Tooltip>(
          find.descendant(
            of: agentsRow,
            matching: find.byWidgetPredicate(
              (w) =>
                  w is Tooltip &&
                  w.message ==
                      '/home/john/Documents/muop-ecosystem/muop-agent/AGENTS.md',
            ),
          ),
        );
        expect(
          pathTooltip.message,
          '/home/john/Documents/muop-ecosystem/muop-agent/AGENTS.md',
        );

        // Percent < 0,1 hiện <0,1%
        expect(find.text('<0,1%'), findsOneWidget);
        // Mục deferred bị bỏ khỏi khối nguồn
        expect(
          find.byKey(const Key('context-source-mcp_deferred_item')),
          findsNothing,
        );

        // Hint warn và info hiện đầy đủ
        expect(find.text('AGENTS.md chiếm 41,6% cửa sổ'), findsOneWidget);
        expect(
          find.text('Nên tách bớt tài liệu ít dùng sang file riêng.'),
          findsOneWidget,
        );
        expect(find.text('Có thể bật tự nén sớm hơn'), findsOneWidget);

        // _MessagesBlock đổi 'Chưa phân loại' khi có instructions_rendered
        await tester.scrollUntilVisible(
          find.byKey(const Key('context-messages-block')),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        expect(
          find.text('Bản render hướng dẫn project (trùng nội dung)'),
          findsOneWidget,
        );
        expect(find.text('Chưa phân loại'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('hiện tối đa 5 thẻ gợi ý dù payload có nhiều hơn', (
      tester,
    ) async {
      final manyHints = [
        for (var i = 0; i < 7; i++)
          {
            'severity': i.isEven ? 'warn' : 'info',
            'sourceId': '',
            'title': 'Gợi ý số $i',
            'detail': 'Chi tiết $i',
          },
      ];
      final repo = _FakeRepo(
        (_, _) async => ContextUsage.fromJson(richJson(hints: manyHints)),
      );
      await tester.pumpWidget(
        _host(
          ContextUsageView(
            serverAddress: 'x',
            conversationId: 'c1',
            repository: repo,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Gợi ý số 0'), findsOneWidget);
      expect(find.text('Gợi ý số 4'), findsOneWidget);
      expect(find.text('Gợi ý số 5'), findsNothing);
      expect(find.text('Gợi ý số 6'), findsNothing);
    });

    testWidgets(
      'Xem tất cả (N) mở rộng và Thu gọn khi hơn 8 nguồn; bấm hint mở rộng tới dòng bị ẩn',
      (tester) async {
        // 3 nguồn chính (bỏ 1 deferred) + 8 nguồn phụ = 11 nguồn hoạt động
        final repo = _FakeRepo(
          (_, _) async => ContextUsage.fromJson(
            richJson(
              extraSources: 8,
              hints: [
                {
                  'severity': 'warn',
                  'sourceId': 'memory_tiny',
                  'title': 'Kiểm tra bộ nhớ nhỏ cuối danh sách',
                  'detail': 'Bấm để mở rộng và cuộn tới dòng MEMORY.md.',
                },
              ],
            ),
          ),
        );
        await tester.pumpWidget(
          _host(
            ContextUsageView(
              serverAddress: 'x',
              conversationId: 'c1',
              repository: repo,
            ),
            size: const Size(340, 800),
          ),
        );
        await tester.pumpAndSettle();

        // Ban đầu chỉ hiện 8 nguồn đầu, memory_tiny (120 token, cuối bảng) đang ẩn
        expect(find.text('Xem tất cả (11)'), findsOneWidget);
        expect(find.byKey(const Key('context-source-memory_tiny')), findsNothing);

        // Bấm 'Xem tất cả (11)' mở rộng tại chỗ
        final toggle = find.byKey(const Key('context-sources-toggle'));
        await tester.ensureVisible(toggle);
        await tester.pumpAndSettle();
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(find.text('Thu gọn'), findsOneWidget);
        expect(
          find.byKey(const Key('context-source-memory_tiny')),
          findsOneWidget,
        );

        // Bấm 'Thu gọn' ẩn lại
        await tester.ensureVisible(toggle);
        await tester.pumpAndSettle();
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(find.text('Xem tất cả (11)'), findsOneWidget);
        expect(find.byKey(const Key('context-source-memory_tiny')), findsNothing);

        // Cuộn lên bấm hint trỏ vào dòng đang bị thu gọn -> tự mở rộng và cuộn tới dòng đó
        await tester.drag(
          find.byKey(const Key('context-usage-data')),
          const Offset(0, 1000),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('context-hint-0')));
        await tester.pumpAndSettle();
        expect(find.text('Thu gọn'), findsOneWidget);
        expect(
          find.byKey(const Key('context-source-memory_tiny')),
          findsOneWidget,
        );

        // Cho timer đánh dấu (2s) kết thúc sạch
        await tester.pump(const Duration(seconds: 3));
      },
    );

    testWidgets('icon note hiện nội dung ghi chú tại chỗ và đóng khi bấm lại', (
      tester,
    ) async {
      final repo = _FakeRepo((_, _) async => ContextUsage.fromJson(richJson()));
      await tester.pumpWidget(
        _host(
          ContextUsageView(
            serverAddress: 'x',
            conversationId: 'c1',
            repository: repo,
          ),
        ),
      );
      await tester.pumpAndSettle();

      const noteText =
          'Bản render AGENTS.md trong tin nhắn bị CLI đếm trùng với file gốc.';
      expect(find.text(noteText), findsNothing);

      final noteBtn = find.byKey(
        const Key('context-source-note-instructions_rendered'),
      );
      expect(noteBtn, findsOneWidget);
      await tester.tap(noteBtn);
      await tester.pumpAndSettle();
      expect(find.text(noteText), findsOneWidget);

      await tester.tap(noteBtn);
      await tester.pumpAndSettle();
      expect(find.text(noteText), findsNothing);
    });

    testWidgets('nút copy đường dẫn ghi vào Clipboard và đổi icon tạm thời', (
      tester,
    ) async {
      String? copiedText;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copiedText = (call.arguments as Map<dynamic, dynamic>)['text']
                as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      final repo = _FakeRepo((_, _) async => ContextUsage.fromJson(richJson()));
      await tester.pumpWidget(
        _host(
          ContextUsageView(
            serverAddress: 'x',
            conversationId: 'c1',
            repository: repo,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final copyBtn = find.byKey(
        const Key('context-source-copy-instructions_agents_md'),
      );
      expect(copyBtn, findsOneWidget);
      expect(
        find.descendant(
          of: copyBtn,
          matching: find.byIcon(Icons.content_copy_rounded),
        ),
        findsOneWidget,
      );

      await tester.tap(copyBtn);
      await tester.pump();
      expect(
        copiedText,
        '/home/john/Documents/muop-ecosystem/muop-agent/AGENTS.md',
      );
      expect(
        find.descendant(of: copyBtn, matching: find.byIcon(Icons.check_rounded)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: copyBtn, matching: find.text('Đã sao chép')),
        findsOneWidget,
      );

      // Sau 1,5 giây tự trở lại icon sao chép
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: copyBtn,
          matching: find.byIcon(Icons.content_copy_rounded),
        ),
        findsOneWidget,
      );
    });

    testWidgets('estimated không có sources hiện dòng giải thích dự phòng', (
      tester,
    ) async {
      final repo = _FakeRepo(
        (_, _) async => ContextUsage.fromJson(_json(estimated: true)),
      );
      await tester.pumpWidget(
        _host(
          ContextUsageView(
            serverAddress: 'x',
            conversationId: 'c1',
            repository: repo,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('context-sources-block')), findsNothing);
      expect(
        find.byKey(const Key('context-sources-estimated-note')),
        findsOneWidget,
      );
      expect(
        find.text(
          'Chưa có dữ liệu phân rã theo file cho phiên này; chỉ có tổng token là số đo thật.',
        ),
        findsOneWidget,
      );
    });

    testWidgets(
      'agy và Codex có sources theo file hiện khối nguồn, chip Tệp đã đọc và gợi ý',
      (tester) async {
        expect(groupLabel('file'), 'Tệp đã đọc');
        final codexJson = {
          ..._json(estimated: true),
          'provider': 'codex',
          'model': 'codex:gpt-6',
          'totalTokens': 20000,
          'maxTokens': 400000,
          'percentage': 5.0,
          'sources': [
            {
              'id': 'instruction:/work/demo/AGENTS.md',
              'group': 'instructions',
              'label': 'AGENTS.md',
              'path': '/work/demo/AGENTS.md',
              'bytes': 40000,
              'tokens': 10000,
              'percent': 50.0,
              'estimated': true,
              'deferred': false,
              'note': 'Ước tính (≈ 4 byte/token) từ khối AGENTS.md trong rollout Codex.',
            },
            {
              'id': 'file:/work/demo/src/app.rs',
              'group': 'file',
              'label': 'app.rs',
              'path': '/work/demo/src/app.rs',
              'bytes': 8000,
              'tokens': 2000,
              'percent': 10.0,
              'estimated': true,
              'deferred': false,
              'note': 'Đọc qua công cụ read_file.',
            },
          ],
          'hints': [
            {
              'severity': 'warn',
              'sourceId': 'instruction:/work/demo/AGENTS.md',
              'title': 'AGENTS.md chiếm 50% cửa sổ ngữ cảnh',
              'detail': '39 KB ≈ 10K token và được nạp MỖI lượt.',
            },
          ],
        };
        final repo = _FakeRepo((_, _) async => ContextUsage.fromJson(codexJson));
        await tester.pumpWidget(
          _host(
            ContextUsageView(
              serverAddress: 'x',
              conversationId: 'c-codex',
              repository: repo,
            ),
            size: const Size(340, 800),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('context-sources-block')), findsOneWidget);
        expect(
          find.byKey(const Key('context-sources-estimated-note')),
          findsNothing,
        );
        expect(find.byKey(const Key('context-hints')), findsOneWidget);
        expect(find.text('Tệp đã đọc'), findsOneWidget);
        expect(find.text('app.rs'), findsOneWidget);
        expect(find.text('AGENTS.md chiếm 50% cửa sổ ngữ cảnh'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('payload cũ không sources thì ẩn khối nguồn, không báo lỗi', (
      tester,
    ) async {
      final repo = _FakeRepo((_, _) async => ContextUsage.fromJson(_json()));
      await tester.pumpWidget(
        _host(
          ContextUsageView(
            serverAddress: 'x',
            conversationId: 'c1',
            repository: repo,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('context-sources-block')), findsNothing);
      expect(
        find.byKey(const Key('context-sources-estimated-note')),
        findsNothing,
      );
      expect(find.byKey(const Key('context-hints')), findsNothing);
      expect(find.byKey(const Key('context-usage-error')), findsNothing);
      // Không có instructions_rendered thì giữ nguyên nhãn 'Chưa phân loại'
      await tester.scrollUntilVisible(
        find.byKey(const Key('context-messages-block')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('Chưa phân loại'), findsOneWidget);
    });

    testWidgets('reduce motion không animate khi mở rộng/thu gọn khối nguồn', (
      tester,
    ) async {
      final repo = _FakeRepo(
        (_, _) async => ContextUsage.fromJson(richJson(extraSources: 8)),
      );
      await tester.pumpWidget(
        _host(
          ContextUsageView(
            serverAddress: 'x',
            conversationId: 'c1',
            repository: repo,
          ),
          disableAnimations: true,
        ),
      );
      await tester.pump();
      await tester.pump();

      // Khi bật reduce motion: không dựng AnimatedSize, AnimatedSwitcher có duration = 0
      expect(
        find.byKey(const Key('context-sources-animated-size')),
        findsNothing,
      );
      final toggle = find.byKey(const Key('context-sources-toggle'));
      final switcher = tester.widget<AnimatedSwitcher>(
        find.descendant(of: toggle, matching: find.byType(AnimatedSwitcher)),
      );
      expect(switcher.duration, Duration.zero);

      await tester.ensureVisible(toggle);
      await tester.pump();
      await tester.tap(toggle);
      // Một khung hình duy nhất đã hiện xong vì không animate
      await tester.pump();
      expect(
        find.byKey(const Key('context-source-memory_tiny')),
        findsOneWidget,
      );
      expect(find.text('Thu gọn'), findsOneWidget);
    });

    testWidgets(
      'làm mới khi có nguồn/gợi ý giữ số cũ lúc đang tải rồi cập nhật tại chỗ',
      (tester) async {
        Completer<ContextUsage>? pending;
        final repo = _FakeRepo((_, refresh) {
          if (!refresh) return Future.value(ContextUsage.fromJson(richJson()));
          pending = Completer<ContextUsage>();
          return pending!.future;
        });
        await tester.pumpWidget(
          _host(
            ContextUsageView(
              serverAddress: 'x',
              conversationId: 'c1',
              repository: repo,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('~84,5K'), findsOneWidget);

        await tester.tap(find.byKey(const Key('context-usage-refresh')));
        await tester.pump();
        expect(find.byKey(const Key('context-usage-refreshing')), findsOneWidget);
        expect(find.text('~84,5K'), findsOneWidget);

        final updated = richJson();
        final updatedSources = (updated['sources'] as List<Map<String, dynamic>>);
        updatedSources[0] = {
          ...updatedSources[0],
          'tokens': 50000,
          'percent': 25.0,
        };
        pending!.complete(ContextUsage.fromJson(updated));
        await tester.pumpAndSettle();
        expect(find.text('~50K'), findsOneWidget);
        expect(find.text('25,0%'), findsOneWidget);
      },
    );

    for (final size in const [Size(360, 640), Size(320, 568)]) {
      testWidgets(
        'khối nguồn và gợi ý trên mobile ${size.width.toInt()}x${size.height.toInt()} không tràn',
        (tester) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);

          final repo = _FakeRepo(
            (_, _) async => ContextUsage.fromJson(richJson(extraSources: 8)),
          );
          await tester.pumpWidget(
            MaterialApp(
              theme: buildAppTheme(
                seedColor: const Color(0xFF4C8DFF),
                brightness: Brightness.dark,
              ),
              home: ContextUsageScreen(
                serverAddress: 'x',
                conversationId: 'c1',
                repository: repo,
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.byKey(const Key('context-sources-block')), findsOneWidget);
          expect(find.byKey(const Key('context-hints')), findsOneWidget);
          expect(tester.takeException(), isNull);

          // Mở note và bấm copy trên màn hình hẹp vẫn không tràn
          await tester.tap(
            find.byKey(const Key('context-source-copy-instructions_agents_md')),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);

          await tester.tap(
            find.byKey(const Key('context-source-note-instructions_rendered')),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);

          // Mở rộng toàn bộ nguồn và cuộn hết xuống cuối
          final toggle = find.byKey(const Key('context-sources-toggle'));
          await tester.ensureVisible(toggle);
          await tester.pumpAndSettle();
          await tester.tap(toggle);
          await tester.pumpAndSettle();
          await tester.drag(
            find.byKey(const Key('context-usage-data')),
            const Offset(0, -2500),
          );
          await tester.pumpAndSettle();
          await tester.pump(const Duration(milliseconds: 1600));
          expect(tester.takeException(), isNull);
        },
      );
    }
  });
}
