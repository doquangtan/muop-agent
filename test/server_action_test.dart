import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/core/network/server_action.dart';

/// Thao tác ghi trên máy chủ (xóa/ẩn): chỉ thành công khi máy chủ trả `ok: true`, không ném lỗi ra ngoài.
void main() {
  late HttpServer server;
  late Uri base;
  Map<String, Object?>? lastBody;
  String? lastPath;
  int status = 200;
  String responseBody = '{"ok":true,"message":"Đã xóa conversation"}';

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = Uri.parse('http://127.0.0.1:${server.port}');
    server.listen((request) async {
      lastPath = request.uri.path;
      final raw = await utf8.decoder.bind(request).join();
      lastBody = (jsonDecode(raw) as Map).cast<String, Object?>();
      request.response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(responseBody);
      await request.response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
    status = 200;
    responseBody = '{"ok":true,"message":"Đã xóa conversation"}';
  });

  test(
    'máy chủ xác nhận ok: trả thành công kèm thông điệp và gửi đúng body',
    () async {
      final result = await postServerAction(
        base.resolve('/api/conversation/delete'),
        {'conversationId': 'abc-1'},
        failureMessage: 'Không xóa được conversation',
      );
      expect(result.ok, isTrue);
      expect(result.message, 'Đã xóa conversation');
      expect(result.error, isEmpty);
      expect(lastPath, '/api/conversation/delete');
      expect(lastBody, {'conversationId': 'abc-1'});
    },
  );

  test(
    'máy chủ từ chối (409) với lý do: dùng đúng lý do của máy chủ',
    () async {
      status = 409;
      responseBody = '{"ok":false,"error":"Conversation đang có lượt chạy. Hãy dừng lượt trước khi xóa."}';
      final result = await postServerAction(
        base.resolve('/api/conversation/delete'),
        {'conversationId': 'abc-1'},
        failureMessage: 'Không xóa được conversation',
      );
      expect(result.ok, isFalse);
      expect(
        result.error,
        'Conversation đang có lượt chạy. Hãy dừng lượt trước khi xóa.',
      );
    },
  );

  test('phản hồi không phải JSON: thất bại với thông điệp mặc định', () async {
    status = 500;
    responseBody = '<html>lỗi</html>';
    final result = await postServerAction(base.resolve('/api/project/delete'), {
      'name': 'demo',
    }, failureMessage: 'Không xóa được project');
    expect(result.ok, isFalse);
    expect(result.error, 'Không xóa được project');
  });

  test('máy chủ không kết nối được: không ném lỗi, trả thất bại', () async {
    await server.close(force: true);
    final result = await postServerAction(base.resolve('/api/project/delete'), {
      'name': 'demo',
    }, failureMessage: 'Không xóa được project');
    expect(result.ok, isFalse);
    expect(result.error, contains('không kết nối được máy chủ'));
  });
}
