import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/context_usage/domain/context_usage.dart';

Map<String, dynamic> _basePayload() => {
  'ok': true,
  'error': '',
  'conversationId': 'conv-real-1',
  'provider': 'agy',
  'model': 'gemini-2.5-pro',
  'estimated': true,
  'sourceNote': 'Ước tính từ nguồn file trên máy chủ.',
  'totalTokens': 203266,
  'maxTokens': 1000000,
  'percentage': 20.33,
  'autoCompactThreshold': null,
  'categories': const [],
  'messages': null,
  'sections': const [],
  'fetchedAt': '2026-12-25T13:58:00Z',
};

void main() {
  test('ContextUsage.fromJson đọc đầy đủ sources và hints từ payload thật', () {
    final u = ContextUsage.fromJson({
      ..._basePayload(),
      'sources': [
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
          'note': 'File hướng dẫn quá lớn',
        },
        {
          'id': 'instructions_rendered',
          'group': 'instructions',
          'label': 'Hướng dẫn đã render',
          'path': '',
          'bytes': 0,
          'tokens': 80816,
          'percent': 39.76,
          'estimated': true,
          'deferred': false,
          'note': '',
        },
        {
          'id': 'mcp_deferred',
          'group': 'mcp',
          'label': 'MCP tools (chờ nạp)',
          'path': '',
          'bytes': 0,
          'tokens': 13113,
          'percent': 6.45,
          'estimated': false,
          'deferred': true,
          'note': 'Chưa nạp vào context',
        },
      ],
      'hints': [
        {
          'severity': 'warn',
          'sourceId': 'instructions_agents_md',
          'title': 'AGENTS.md chiếm quá nhiều context',
          'detail': 'Cân nhắc tách nhỏ hoặc rút gọn file 378,1 KB này.',
        },
        {
          'severity': 'info',
          'sourceId': 'mcp_deferred',
          'title': 'Tool MCP đang trì hoãn',
          'detail': 'Chỉ nạp khi được gọi.',
        },
      ],
    });

    expect(u.sources, hasLength(3));
    final agents = u.sources[0];
    expect(agents.id, 'instructions_agents_md');
    expect(agents.group, 'instructions');
    expect(agents.label, 'AGENTS.md');
    expect(
      agents.path,
      '/home/john/Documents/muop-ecosystem/muop-agent/AGENTS.md',
    );
    expect(agents.bytes, 387147);
    expect(agents.tokens, 84498);
    expect(agents.percent, 41.57);
    expect(agents.estimated, isTrue);
    expect(agents.deferred, isFalse);
    expect(agents.note, 'File hướng dẫn quá lớn');
    expect(agents.sizeLabel, '378,1 KB');
    expect(formatContextTokens(agents.tokens), '84,5K');

    final rendered = u.sources[1];
    expect(rendered.id, 'instructions_rendered');
    expect(rendered.tokens, 80816);
    expect(rendered.bytes, 0);
    expect(rendered.sizeLabel, '');

    expect(u.hints, hasLength(2));
    expect(u.hints[0].severity, 'warn');
    expect(u.hints[0].sourceId, 'instructions_agents_md');
    expect(u.hints[0].title, 'AGENTS.md chiếm quá nhiều context');
    expect(u.hints[1].severity, 'info');
  });

  test('payload cũ không có sources và hints vẫn parse được thành rỗng', () {
    final u = ContextUsage.fromJson(_basePayload());
    expect(u.ok, isTrue);
    expect(u.sources, isEmpty);
    expect(u.hints, isEmpty);

    final empty = ContextUsage.fromJson(const {});
    expect(empty.sources, isEmpty);
    expect(empty.hints, isEmpty);

    final failure = ContextUsage.failure('c1', 'Lỗi mạng');
    expect(failure.sources, isEmpty);
    expect(failure.hints, isEmpty);
  });

  test('fromJson chịu được số lẫn lộn int/double/chuỗi/null và trường thiếu', () {
    final intPercent = ContextSource.fromJson({
      'id': 's1',
      'bytes': 2048.9,
      'tokens': 120.7,
      'percent': 12,
    });
    expect(intPercent.bytes, 2048);
    expect(intPercent.tokens, 120);
    expect(intPercent.percent, 12.0);
    expect(intPercent.group, '');
    expect(intPercent.label, '');
    expect(intPercent.path, '');
    expect(intPercent.note, '');
    expect(intPercent.estimated, isFalse);
    expect(intPercent.deferred, isFalse);

    final badTypes = ContextSource.fromJson({
      'id': 123,
      'group': null,
      'label': true,
      'path': const [],
      'bytes': '387147',
      'tokens': '84498',
      'percent': '41.57',
      'estimated': 'true',
      'deferred': 1,
      'note': null,
    });
    expect(badTypes.id, '');
    expect(badTypes.group, '');
    expect(badTypes.label, '');
    expect(badTypes.path, '');
    expect(badTypes.bytes, 0);
    expect(badTypes.tokens, 0);
    expect(badTypes.percent, 0.0);
    expect(badTypes.estimated, isFalse);
    expect(badTypes.deferred, isFalse);
    expect(badTypes.note, '');

    final emptyHint = ContextHint.fromJson({
      'severity': null,
      'sourceId': 99,
    });
    expect(emptyHint.severity, '');
    expect(emptyHint.sourceId, '');
    expect(emptyHint.title, '');
    expect(emptyHint.detail, '');

    final mixedUsage = ContextUsage.fromJson({
      ..._basePayload(),
      'percentage': 'not-a-number',
      'sources': ['bỏ qua', ContextSource.fromJson(const {}).toString()],
      'hints': [null, 42],
    });
    expect(mixedUsage.percentage, 0.0);
    expect(mixedUsage.sources, isEmpty);
    expect(mixedUsage.hints, isEmpty);
  });

  test('sizeLabel định dạng B/KB/MB dấu phẩy tiếng Việt', () {
    expect(const ContextSource(bytes: 0).sizeLabel, '');
    expect(const ContextSource(bytes: -10).sizeLabel, '');
    expect(const ContextSource(bytes: 1).sizeLabel, '1 B');
    expect(const ContextSource(bytes: 512).sizeLabel, '512 B');
    expect(const ContextSource(bytes: 1024).sizeLabel, '1 KB');
    expect(const ContextSource(bytes: 1536).sizeLabel, '1,5 KB');
    expect(const ContextSource(bytes: 387147).sizeLabel, '378,1 KB');
    expect(const ContextSource(bytes: 1048576).sizeLabel, '1 MB');
    expect(const ContextSource(bytes: 1572864).sizeLabel, '1,5 MB');
  });

  test('groupLabel trả nhãn tiếng Việt và giữ nguyên nhóm lạ', () {
    expect(groupLabel('instructions'), 'Hướng dẫn project');
    expect(groupLabel('memory'), 'Bộ nhớ');
    expect(groupLabel('skill'), 'Skill');
    expect(groupLabel('mcp'), 'MCP');
    expect(groupLabel('system'), 'Hệ thống');
    expect(groupLabel('attachment'), 'Đính kèm');
    expect(groupLabel('message'), 'Tin nhắn');
    expect(groupLabel('custom_group'), 'custom_group');
    expect(groupLabel(''), '');
  });

  test('topSources bỏ deferred và tokens==0, sắp giảm dần, cắt n', () {
    final sources = const [
      ContextSource(id: 'small', tokens: 500),
      ContextSource(id: 'deferred', tokens: 99999, deferred: true),
      ContextSource(id: 'zero', tokens: 0),
      ContextSource(id: 'rendered', tokens: 80816),
      ContextSource(id: 'agents', tokens: 84498),
      ContextSource(id: 'mid', tokens: 4000),
    ];
    final u = ContextUsage(
      ok: true,
      error: '',
      conversationId: 'c1',
      provider: 'agy',
      model: '',
      estimated: true,
      sourceNote: '',
      totalTokens: 0,
      maxTokens: 0,
      percentage: 0,
      autoCompactThreshold: null,
      categories: const [],
      messages: null,
      sections: const [],
      fetchedAt: '',
      sources: sources,
    );

    expect(
      u.topSources(2).map((s) => s.id).toList(),
      ['agents', 'rendered'],
    );
    expect(
      u.topSources(10).map((s) => s.id).toList(),
      ['agents', 'rendered', 'mid', 'small'],
    );
    expect(u.topSources(0), isEmpty);
    expect(u.topSources(-3), isEmpty);
    // Không làm thay đổi thứ tự list gốc
    expect(u.sources.first.id, 'small');
  });
}
