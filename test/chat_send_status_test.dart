import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/chat/data/chat_repository_impl.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';

class _FakeSocketGateway implements SocketGateway {
  final _empty = Stream<dynamic>.empty();

  @override
  Stream<dynamic> on(String event) => _empty;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late HttpServer server;
  late String address;
  late ChatRepositoryImpl repo;
  late void Function(HttpRequest req) handler;

  setUp(() async {
    handler = (req) async {
      req.response.statusCode = 404;
      await req.response.close();
    };
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    address = 'http://127.0.0.1:${server.port}';
    repo = ChatRepositoryImpl(_FakeSocketGateway());
    server.listen((req) => handler(req));
  });

  tearDown(() async {
    await server.close(force: true);
  });

  void replyJson(HttpRequest req, int status, Map<String, dynamic> body) {
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(body));
    req.response.close();
  }

  test(
    'POST /api/chat/send trả accepted kèm clientMessageId và rootId',
    () async {
      Map<String, dynamic>? received;
      handler = (req) async {
        final raw = await utf8.decodeStream(req);
        received = jsonDecode(raw) as Map<String, dynamic>;
        replyJson(req, 200, {
          'ok': true,
          'status': 'accepted',
          'clientMessageId': received!['clientMessageId'],
          'conversationId': 'conv-child',
          'rootId': 'root-1',
          'projectPath': '/p',
          'source': 'agy',
          'delivery': 'steer',
          'error': '',
        });
      };

      final res = await repo.sendRemoteChatPrompt(
        address: address,
        prompt: 'chào',
        projectPath: '/p',
        clientMessageId: 'cm-100',
      );
      expect(received?['clientMessageId'], 'cm-100');
      expect(res.ok, isTrue);
      expect(res.status, ChatSendStatus.accepted);
      expect(res.isAccepted, isTrue);
      expect(res.clientMessageId, 'cm-100');
      expect(res.conversationId, 'conv-child');
      expect(res.rootId, 'root-1');
      expect(res.effectiveRoomId, 'root-1');
      expect(res.source, 'agy');
      expect(res.delivery, 'steer');
    },
  );

  test('POST /api/chat/send accepted có thể chưa có ID room', () async {
    handler = (req) async {
      await utf8.decodeStream(req);
      replyJson(req, 200, {
        'ok': true,
        'status': 'accepted',
        'clientMessageId': 'cm-wait-id',
        'conversationId': '',
        'rootId': '',
        'source': 'claude-cli',
        'delivery': '',
        'error': '',
      });
    };

    final res = await repo.sendRemoteChatPrompt(
      address: address,
      prompt: 'tin đầu',
      projectPath: '/p',
      clientMessageId: 'cm-wait-id',
    );
    expect(res.isAccepted, isTrue);
    expect(res.isWaitingForRoomId, isTrue);
    expect(res.effectiveRoomId, isEmpty);
  });

  test(
    'POST /api/chat/send HTTP 400 và 409 ánh xạ thành lỗi xác định (failed)',
    () async {
      handler = (req) async {
        await utf8.decodeStream(req);
        replyJson(req, 409, {
          'ok': false,
          'status': 'failed',
          'clientMessageId': 'cm-conflict',
          'error': 'xung đột nội dung',
        });
      };

      final res = await repo.sendRemoteChatPrompt(
        address: address,
        prompt: 'x',
        projectPath: '/p',
        clientMessageId: 'cm-conflict',
      );
      expect(res.ok, isFalse);
      expect(res.status, ChatSendStatus.failed);
      expect(res.isDefinitiveFailure, isTrue);
      expect(res.error, 'xung đột nội dung');
    },
  );

  test(
    'POST /api/chat/send HTTP 502 không phải JSON ánh xạ thành unknown',
    () async {
      handler = (req) async {
        await utf8.decodeStream(req);
        req.response.statusCode = 502;
        req.response.write('Bad Gateway');
        await req.response.close();
      };

      final res = await repo.sendRemoteChatPrompt(
        address: address,
        prompt: 'x',
        projectPath: '/p',
        clientMessageId: 'cm-502',
      );
      expect(res.ok, isFalse);
      expect(res.status, ChatSendStatus.unknown);
      expect(res.needsStatusLookup, isTrue);
      expect(res.clientMessageId, 'cm-502');
    },
  );

  test(
    'POST /api/chat/send tương thích phản hồi cũ không có trường status',
    () async {
      handler = (req) async {
        await utf8.decodeStream(req);
        replyJson(req, 200, {
          'ok': true,
          'conversationId': 'legacy-1',
          'projectPath': '/p',
          'source': 'codex',
          'delivery': '',
        });
      };

      final res = await repo.sendRemoteChatPrompt(
        address: address,
        prompt: 'x',
        projectPath: '/p',
        clientMessageId: 'cm-legacy',
      );
      expect(res.status, ChatSendStatus.accepted);
      expect(res.effectiveRoomId, 'legacy-1');
      expect(res.clientMessageId, 'cm-legacy');
    },
  );

  test(
    'GET /api/chat/message-status gửi đúng query và đọc đủ trạng thái',
    () async {
      Uri? seenUri;
      var currentStatus = 'pending';
      handler = (req) async {
        seenUri = req.uri;
        replyJson(req, 200, {
          'ok': currentStatus == 'accepted',
          'status': currentStatus,
          'clientMessageId': req.uri.queryParameters['clientMessageId'],
          'conversationId': currentStatus == 'accepted' ? 'c9' : '',
          'rootId': currentStatus == 'accepted' ? 'r9' : '',
          'source': 'agy',
          'delivery': '',
          'error': currentStatus == 'failed' ? 'bị từ chối' : '',
        });
      };

      final pending = await repo.fetchMessageStatus(
        address: address,
        clientMessageId: 'cm-lookup',
      );
      expect(seenUri?.path, '/api/chat/message-status');
      expect(seenUri?.queryParameters['clientMessageId'], 'cm-lookup');
      expect(pending.status, ChatSendStatus.pending);
      expect(pending.needsStatusLookup, isTrue);

      currentStatus = 'accepted';
      final accepted = await repo.fetchMessageStatus(
        address: address,
        clientMessageId: 'cm-lookup',
      );
      expect(accepted.status, ChatSendStatus.accepted);
      expect(accepted.effectiveRoomId, 'r9');

      currentStatus = 'failed';
      final failed = await repo.fetchMessageStatus(
        address: address,
        clientMessageId: 'cm-lookup',
      );
      expect(failed.status, ChatSendStatus.failed);
      expect(failed.isDefinitiveFailure, isTrue);
      expect(failed.error, 'bị từ chối');

      currentStatus = 'unknown';
      final unknown = await repo.fetchMessageStatus(
        address: address,
        clientMessageId: 'cm-lookup',
      );
      expect(unknown.status, ChatSendStatus.unknown);
      expect(unknown.needsStatusLookup, isTrue);
    },
  );

  test(
    'GET /api/chat/message-status timeout trả unknown và mã rỗng trả failed',
    () async {
      handler = (req) async {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        replyJson(req, 200, {'ok': true, 'status': 'accepted'});
      };

      final timedOut = await repo.fetchMessageStatus(
        address: address,
        clientMessageId: 'cm-slow',
        timeout: const Duration(milliseconds: 50),
      );
      expect(timedOut.status, ChatSendStatus.unknown);
      expect(timedOut.needsStatusLookup, isTrue);
      expect(timedOut.clientMessageId, 'cm-slow');

      final empty = await repo.fetchMessageStatus(
        address: address,
        clientMessageId: '   ',
      );
      expect(empty.status, ChatSendStatus.failed);
    },
  );

  test(
    'POST /api/chat/handoff đọc status/rootId và ánh xạ lỗi mạng thành unknown',
    () async {
      handler = (req) async {
        await utf8.decodeStream(req);
        replyJson(req, 200, {
          'ok': true,
          'status': 'accepted',
          'clientMessageId': 'cm-handoff',
          'conversationId': 'conv-target',
          'rootId': 'root-target',
          'projectPath': '/p',
          'source': 'claude-cli',
          'delivery': '',
        });
      };

      final okRes = await repo.sendHandoffPrompt(
        address: address,
        conversationId: 'conv-src',
        prompt: 'chuyển provider',
        projectPath: '/p',
        model: 'claude:sonnet',
        clientMessageId: 'cm-handoff',
      );
      expect(okRes.status, ChatSendStatus.accepted);
      expect(okRes.effectiveRoomId, 'root-target');

      await server.close(force: true);
      final netErr = await repo.sendHandoffPrompt(
        address: address,
        conversationId: 'conv-src',
        prompt: 'chuyển provider',
        projectPath: '/p',
        model: 'claude:sonnet',
        clientMessageId: 'cm-handoff-2',
      );
      expect(netErr.status, ChatSendStatus.unknown);
      expect(netErr.clientMessageId, 'cm-handoff-2');
      // Re-open so tearDown completes cleanly
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    },
  );
}
