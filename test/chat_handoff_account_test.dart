import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/chat/data/chat_repository_impl.dart';
import 'package:muop_agent/features/chat/domain/chat_repository.dart';

class _FakeSocketGateway implements SocketGateway {
  final _empty = Stream<dynamic>.empty();

  @override
  Stream<dynamic> on(String event) => _empty;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('buildHandoffPayload', () {
    Map<String, dynamic> build({
      String model = 'claude-cli:claude-sonnet-5-5',
      String? accountId,
      String agyAccountId = '',
    }) => buildHandoffPayload(
      conversationId: 'conv-src',
      prompt: 'hi',
      projectPath: '/p',
      model: model,
      accountId: accountId,
      agyAccountId: agyAccountId,
    );

    test('có accountId thì gửi đúng giá trị (đã cắt khoảng trắng)', () {
      expect(build(accountId: 'sb-1')['accountId'], 'sb-1');
      expect(build(accountId: '  sb-1 ')['accountId'], 'sb-1');
      expect(build(accountId: 'main')['accountId'], 'main');
    });

    test('thiếu hoặc rỗng accountId thì body không có trường accountId', () {
      expect(build().containsKey('accountId'), isFalse);
      expect(build(accountId: '').containsKey('accountId'), isFalse);
      expect(build(accountId: '   ').containsKey('accountId'), isFalse);
    });

    test('agyAccountId chỉ gắn khi model là agy, không đổi hành vi cũ', () {
      expect(
        buildHandoffPayload(
          conversationId: 'c',
          prompt: 'p',
          projectPath: '/p',
          model: 'agy:gemini-4-argon-medium',
          agyAccountId: 'sb-agy',
        )['agyAccountId'],
        'sb-agy',
      );
      expect(
        build(agyAccountId: 'sb-agy').containsKey('agyAccountId'),
        isFalse,
      );
    });

    test('các trường cũ vẫn có đủ', () {
      final body = build(accountId: 'main');
      expect(body['conversationId'], 'conv-src');
      expect(body['prompt'], 'hi');
      expect(body['projectPath'], '/p');
      expect(body['model'], 'claude-cli:claude-sonnet-5-5');
      expect(body['agentName'], '');
      expect(body['images'], isEmpty);
      expect(body.containsKey('clientMessageId'), isFalse);
    });
  });

  group('ChatRepositoryImpl gửi /api/chat/handoff', () {
    late HttpServer server;
    late String address;
    late ChatRepositoryImpl repo;
    late Map<String, dynamic> received;

    setUp(() async {
      received = {};
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      address = 'http://127.0.0.1:${server.port}';
      repo = ChatRepositoryImpl(_FakeSocketGateway());
      server.listen((req) async {
        final raw = await utf8.decodeStream(req);
        if (req.uri.path == '/api/chat/handoff') {
          received = jsonDecode(raw) as Map<String, dynamic>;
        }
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'ok': true,
            'status': 'accepted',
            'conversationId': 'conv-dst',
            'projectPath': '/p',
            'clientMessageId': received['clientMessageId'] ?? '',
          }),
        );
        await req.response.close();
      });
    });

    tearDown(() async {
      await server.close(force: true);
    });

    test('sendHandoffPromptWithCliAccount gửi accountId trong body', () async {
      final result = await repo.sendHandoffPromptWithCliAccount(
        address: address,
        conversationId: 'conv-src',
        prompt: 'hi',
        projectPath: '/p',
        model: 'claude-cli:claude-sonnet-5-5@sb-1',
        accountId: 'sb-1',
      );
      expect(result.ok, isTrue);
      expect(result.conversationId, 'conv-dst');
      expect(received['accountId'], 'sb-1');
      expect(received['model'], 'claude-cli:claude-sonnet-5-5@sb-1');
    });

    test(
      'bàn giao không có tài khoản (đường cũ) không gửi trường accountId',
      () async {
        await repo.sendHandoffPrompt(
          address: address,
          conversationId: 'conv-src',
          prompt: 'hi',
          projectPath: '/p',
          model: 'claude-cli:claude-sonnet-5-5',
        );
        expect(received.containsKey('accountId'), isFalse);
        expect(received.containsKey('agyAccountId'), isFalse);
      },
    );

    test(
      'sandbox sang main gửi accountId = main qua dispatchChatPrompt',
      () async {
        final outcome = await dispatchChatPrompt(
          repo: repo,
          address: address,
          prompt: 'hi',
          projectPath: '/p',
          conversationId: 'conv-src',
          model: 'claude-cli:claude-sonnet-5-5',
          conversationSource: 'claude-cli',
          conversationAccountId: 'sb-1',
          chosenAccountId: 'main',
        );
        expect(outcome.handedOff, isTrue);
        expect(outcome.result.ok, isTrue);
        expect(received['accountId'], 'main');
        expect(received['model'], 'claude-cli:claude-sonnet-5-5');
      },
    );

    test(
      'sandbox sang sandbox khác gửi đúng accountId và model có hậu tố',
      () async {
        await dispatchChatPrompt(
          repo: repo,
          address: address,
          prompt: 'hi',
          projectPath: '/p',
          conversationId: 'conv-src',
          model: 'claude-cli:claude-sonnet-5-5',
          conversationSource: 'claude-cli',
          conversationAccountId: 'sb-1',
          chosenAccountId: 'sb-2',
        );
        expect(received['accountId'], 'sb-2');
        expect(received['model'], 'claude-cli:claude-sonnet-5-5@sb-2');
      },
    );
  });
}
