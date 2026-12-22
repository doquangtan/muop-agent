import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/chat/data/chat_repository_impl.dart';

/// Hợp đồng HTTP của `POST /api/chat/plan/answer`: đường dẫn, thân JSON và cách đọc lỗi trả về.
/// Dùng máy chủ HTTP cục bộ thật để kiểm tra đúng thứ app gửi đi.
void main() {
  late HttpServer server;
  late String address;
  late Map<String, dynamic>? lastBody;
  late String lastMethod;
  late String lastPath;
  late int status;
  late String responseBody;

  setUp(() async {
    lastBody = null;
    status = 200;
    responseBody = jsonEncode({'ok': true, 'error': ''});
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    address = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      lastMethod = request.method;
      lastPath = request.uri.path;
      final raw = await utf8.decoder.bind(request).join();
      lastBody = raw.isEmpty ? null : jsonDecode(raw) as Map<String, dynamic>;
      request.response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(responseBody);
      await request.response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
  });

  ChatRepositoryImpl repo() => ChatRepositoryImpl(SocketGateway());

  test('gửi approve đúng đường dẫn và khóa, không có góp ý', () async {
    final error = await repo().answerRemotePlan(
      address: address,
      conversationId: 'cid-1',
      requestId: 'req-1',
      decision: 'approve',
    );
    expect(error, isNull);
    expect(lastMethod, 'POST');
    expect(lastPath, '/api/chat/plan/answer');
    expect(lastBody, {
      'conversationId': 'cid-1',
      'requestId': 'req-1',
      'decision': 'approve',
      'feedback': '',
    });
  });

  test('gửi feedback kèm nội dung góp ý nguyên văn', () async {
    final error = await repo().answerRemotePlan(
      address: address,
      conversationId: 'cid-2',
      requestId: 'req-2',
      decision: 'feedback',
      feedback: 'Thêm bước kiểm thử',
    );
    expect(error, isNull);
    expect(lastBody?['decision'], 'feedback');
    expect(lastBody?['feedback'], 'Thêm bước kiểm thử');
  });

  test('máy chủ trả lỗi nghiệp vụ thì trả đúng thông báo đó', () async {
    status = 200;
    responseBody = jsonEncode({
      'ok': false,
      'error': 'Không có kế hoạch đang chờ duyệt',
    });
    final error = await repo().answerRemotePlan(
      address: address,
      conversationId: 'cid-3',
      requestId: 'req-3',
      decision: 'cancel',
    );
    expect(error, 'Không có kế hoạch đang chờ duyệt');
    expect(lastBody?['decision'], 'cancel');
  });

  test('HTTP lỗi không có thông báo thì trả thông báo mặc định tiếng Việt', () async {
    status = 500;
    responseBody = 'boom';
    final error = await repo().answerRemotePlan(
      address: address,
      conversationId: 'cid-4',
      requestId: 'req-4',
      decision: 'approve',
    );
    expect(error, 'Không gửi được quyết định tới máy chủ');
  });

  test('không kết nối được máy chủ thì báo lỗi kết nối, không ném ngoại lệ', () async {
    // Mở rồi đóng một cổng để chắc chắn không có ai lắng nghe
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final deadPort = probe.port;
    await probe.close();
    final error = await repo().answerRemotePlan(
      address: 'http://127.0.0.1:$deadPort',
      conversationId: 'cid-5',
      requestId: 'req-5',
      decision: 'approve',
    );
    expect(error, 'Không kết nối được máy chủ. Thử lại sau.');
  });
}
