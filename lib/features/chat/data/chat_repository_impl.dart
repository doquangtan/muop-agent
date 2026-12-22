import 'dart:async';
import 'dart:convert';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/domain/chat_repository.dart';

class ChatRepositoryImpl implements ChatRepository {
  final SocketGateway _gateway;
  ChatRepositoryImpl(this._gateway) {
    _gateway.on('chat:stream').listen(_onStream);
    // Lượt chạy trên máy phụ (qua cầu nối) đi vào cùng luồng, khóa theo conversation id
    _gateway.on('bridge:chat:stream').listen(_onStream);
  }

  void _onStream(dynamic data) {
    if (_chatStreamController.isClosed || data == null) return;
    try {
      Map<String, dynamic>? map;
      if (data is Map<String, dynamic>) {
        map = data;
      } else if (data is Map) {
        map = Map<String, dynamic>.from(data);
      } else if (data is String) {
        map = jsonDecode(data) as Map<String, dynamic>;
      }
      if (map != null) {
        final streamState = ChatTurnStreamState.fromJson(map);
        _chatStreamController.add(streamState);
      }
    } catch (_) {}
  }

  final StreamController<ChatTurnStreamState> _chatStreamController =
      StreamController<ChatTurnStreamState>.broadcast();

  @override
  Stream<ChatTurnStreamState> get chatStream => _chatStreamController.stream;

  /// Gửi tin nhắn trò chuyện với Agent tới Rust Server
  @override
  Future<ChatSendResult> sendRemoteChatPrompt({
    required String address,
    required String prompt,
    required String projectPath,
    String? conversationId,
    String? agentName,
    String? model,
    List<ChatImageAttachment> images = const [],
    String? clientMessageId,
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      // Ảnh base64 làm body lớn hơn nhiều, nên cho thời gian gửi lâu hơn khi có ảnh
      final sendTimeout = Duration(seconds: images.isEmpty ? 15 : 90);
      final reply = await httpRequest(
        'POST',
        Uri.parse('$baseUrl/api/chat/send'),
        json: {
          'prompt': prompt,
          'projectPath': projectPath,
          'conversationId': conversationId ?? '',
          'agentName': agentName ?? '',
          'model': model ?? '',
          'images': images.map((image) => image.toJson()).toList(),
          if (clientMessageId != null && clientMessageId.isNotEmpty)
            'clientMessageId': clientMessageId,
        },
        timeout: sendTimeout,
      );
      final map = jsonDecode(reply.text) as Map<String, dynamic>;
      if (reply.status == 200 && map['ok'] == true) {
        return ChatSendResult(
          ok: true,
          conversationId: '${map['conversationId'] ?? ''}',
          projectPath: '${map['projectPath'] ?? projectPath}',
          source: '${map['source'] ?? ''}',
          delivery: '${map['delivery'] ?? ''}',
        );
      }
      return ChatSendResult(
        ok: false,
        conversationId: '',
        projectPath: projectPath,
        error: '${map['error'] ?? 'HTTP ${reply.status}'}',
      );
    } catch (e) {
      return ChatSendResult(
        ok: false,
        conversationId: '',
        projectPath: projectPath,
        error: '$e',
      );
    }
  }

  /// Bàn giao lượt sang provider khác: server tạo hoặc tiếp tục conversation đích và trả về id của nó.
  /// Chờ lâu hơn gửi thường vì conversation mới của provider đích có thể mất vài giây để xuất hiện.
  @override
  Future<ChatSendResult> sendHandoffPrompt({
    required String address,
    required String conversationId,
    required String prompt,
    required String projectPath,
    required String model,
    String? agentName,
    List<ChatImageAttachment> images = const [],
    String? clientMessageId,
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final reply = await httpRequest(
        'POST',
        Uri.parse('$baseUrl/api/chat/handoff'),
        json: {
          'conversationId': conversationId,
          'prompt': prompt,
          'projectPath': projectPath,
          'model': model,
          'agentName': agentName ?? '',
          'images': images.map((image) => image.toJson()).toList(),
          if (clientMessageId != null && clientMessageId.isNotEmpty)
            'clientMessageId': clientMessageId,
        },
        timeout: const Duration(seconds: 90),
      );
      final map = jsonDecode(reply.text) as Map<String, dynamic>;
      if (reply.status == 200 && map['ok'] == true) {
        return ChatSendResult(
          ok: true,
          conversationId: '${map['conversationId'] ?? ''}',
          projectPath: '${map['projectPath'] ?? projectPath}',
          source: '${map['source'] ?? ''}',
          delivery: '${map['delivery'] ?? ''}',
        );
      }
      return ChatSendResult(
        ok: false,
        conversationId: '',
        projectPath: projectPath,
        error: '${map['error'] ?? 'HTTP ${reply.status}'}',
      );
    } catch (e) {
      return ChatSendResult(
        ok: false,
        conversationId: '',
        projectPath: projectPath,
        error: '$e',
      );
    }
  }

  /// Trả lời yêu cầu quyền dùng tool qua `POST /api/chat/permission`
  @override
  Future<String?> answerRemotePermission({
    required String address,
    required String conversationId,
    required String requestId,
    required bool allow,
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final reply = await httpRequest(
        'POST',
        Uri.parse('$baseUrl/api/chat/permission'),
        json: {
          'conversationId': conversationId,
          'requestId': requestId,
          'behavior': allow ? 'allow' : 'deny',
        },
        timeout: const Duration(seconds: 8),
      );
      final body = _decodeJsonOrNull(reply.text);
      if (reply.status == 200 && body is Map && body['ok'] == true) {
        return null;
      }
      final error = body is Map ? '${body['error'] ?? ''}' : '';
      return error.isNotEmpty ? error : 'Không gửi được quyết định tới máy chủ';
    } catch (_) {
      return 'Không kết nối được máy chủ. Thử lại sau.';
    }
  }

  /// Quyết định kế hoạch (`ExitPlanMode`) qua `POST /api/chat/plan/answer`
  @override
  Future<String?> answerRemotePlan({
    required String address,
    required String conversationId,
    required String requestId,
    required String decision,
    String feedback = '',
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final reply = await httpRequest(
        'POST',
        Uri.parse('$baseUrl/api/chat/plan/answer'),
        json: {
          'conversationId': conversationId,
          'requestId': requestId,
          'decision': decision,
          'feedback': feedback,
        },
        timeout: const Duration(seconds: 8),
      );
      final body = _decodeJsonOrNull(reply.text);
      if (reply.status == 200 && body is Map && body['ok'] == true) {
        return null;
      }
      final error = body is Map ? '${body['error'] ?? ''}' : '';
      return error.isNotEmpty ? error : 'Không gửi được quyết định tới máy chủ';
    } catch (_) {
      return 'Không kết nối được máy chủ. Thử lại sau.';
    }
  }

  /// Dừng lượt chạy Agent qua Rust Server
  @override
  Future<bool> stopRemoteChatTurn({
    required String address,
    required String conversationId,
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final reply = await httpRequest(
        'POST',
        Uri.parse('$baseUrl/api/chat/stop'),
        json: {'conversationId': conversationId},
        timeout: const Duration(seconds: 4),
      );
      return reply.status == 200;
    } catch (_) {
      return false;
    }
  }
}

/// Đọc JSON của phản hồi; thân không phải JSON (ví dụ lỗi 500 dạng chữ) trả `null` thay vì ném lỗi,
/// để người dùng thấy thông báo đúng thay vì "không kết nối được máy chủ".
Object? _decodeJsonOrNull(String text) {
  if (text.isEmpty) return null;
  try {
    return jsonDecode(text);
  } on FormatException {
    return null;
  }
}
