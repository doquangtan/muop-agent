import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/projects/data/projects_repository_impl.dart';

/// Gateway giả: không có socket thật, `on` trả luồng rỗng (repo chỉ cần lắng nghe `projects:update`).
class _FakeGateway implements SocketGateway {
  @override
  Stream<dynamic> on(String event) => const Stream.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late HttpServer server;
  late List<Uri> requested;
  late ProjectsRepositoryImpl repo;
  late String address;

  setUp(() async {
    requested = <Uri>[];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    address = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      requested.add(request.uri);
      request.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'ok': true, 'items': <Object>[]}));
      await request.response.close();
    });
    repo = ProjectsRepositoryImpl(_FakeGateway());
  });

  tearDown(() async {
    await server.close(force: true);
  });

  test('gửi accountId khi khác rỗng, cùng với path', () async {
    final items = await repo.fetchClaudeExtensions(
      address: address,
      projectPath: '/srv/demo',
      accountId: 'acc-dev',
    );
    expect(items, isNotNull);
    expect(requested, hasLength(1));
    expect(requested.single.path, '/api/claude/extensions');
    expect(requested.single.queryParameters['accountId'], 'acc-dev');
    expect(requested.single.queryParameters['path'], '/srv/demo');
  });

  test('không gửi accountId khi null (tài khoản chính)', () async {
    await repo.fetchClaudeExtensions(
      address: address,
      projectPath: '/srv/demo',
    );
    expect(requested.single.queryParameters.containsKey('accountId'), isFalse);
    expect(requested.single.queryParameters['path'], '/srv/demo');
  });

  test('không gửi accountId khi chỉ có khoảng trắng', () async {
    await repo.fetchClaudeExtensions(address: address, accountId: '   ');
    expect(requested.single.queryParameters.containsKey('accountId'), isFalse);
    expect(requested.single.queryParameters.containsKey('path'), isFalse);
  });

  test('accountId có khoảng trắng đầu/cuối được cắt gọn', () async {
    await repo.fetchClaudeExtensions(address: address, accountId: ' acc-2 ');
    expect(requested.single.queryParameters['accountId'], 'acc-2');
  });

  test('lỗi kết nối trả về null, không ném lỗi', () async {
    final unreachable = ProjectsRepositoryImpl(_FakeGateway());
    final items = await unreachable.fetchClaudeExtensions(
      address: 'http://127.0.0.1:1',
      accountId: 'acc-dev',
    );
    expect(items, isNull);
  });
}
