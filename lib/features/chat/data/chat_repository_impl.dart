import 'dart:async';
import 'dart:convert';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/domain/chat_repository.dart';
import 'package:muop_agent/features/chat/presentation/agy_account_picker.dart'
    show applyAgyAccountField, isAgyChatModel;

/// Dựng body `POST /api/chat/send`. `agyAccountId` chỉ được gắn khi [model] là `agy:*` và
/// khác rỗng; tài khoản chính hoặc provider khác thì không có trường.
Map<String, dynamic> buildChatSendPayload({
  required String prompt,
  required String projectPath,
  String? conversationId,
  String? agentName,
  String? model,
  List<ChatImageAttachment> images = const [],
  String? clientMessageId,
  String? agyAccountId,
  bool pmMode = false,
}) {
  final payload = <String, dynamic>{
    'prompt': prompt,
    'projectPath': projectPath,
    'conversationId': conversationId ?? '',
    'agentName': agentName ?? '',
    'model': model ?? '',
    'images': images.map((image) => image.toJson()).toList(),
    if (clientMessageId != null && clientMessageId.isNotEmpty)
      'clientMessageId': clientMessageId,
    // Chỉ lượt đầu của chat mới bật PM Mode: server lưu trạng thái cho conversation vừa tạo.
    if (pmMode) 'pmMode': true,
  };
  return applyAgyAccountField(
    payload,
    isAgyChatModel(model ?? '') ? agyAccountId : null,
  );
}

/// Dựng body `POST /api/chat/handoff`. `agyAccountId` chỉ gắn khi [model] là `agy:*` và khác rỗng.
/// `accountId` là tài khoản sandbox của conversation ĐÍCH (`main` = tài khoản chính); rỗng/null thì không
/// có trường, server giữ hành vi cũ.
Map<String, dynamic> buildHandoffPayload({
  required String conversationId,
  required String prompt,
  required String projectPath,
  required String model,
  String? agentName,
  List<ChatImageAttachment> images = const [],
  String? clientMessageId,
  String agyAccountId = '',
  String? accountId,
}) {
  final cliAccount = (accountId ?? '').trim();
  return <String, dynamic>{
    'conversationId': conversationId,
    'prompt': prompt,
    'projectPath': projectPath,
    'model': model,
    'agentName': agentName ?? '',
    if (agyAccountId.isNotEmpty && isAgyChatModel(model))
      'agyAccountId': agyAccountId,
    if (cliAccount.isNotEmpty) 'accountId': cliAccount,
    'images': images.map((image) => image.toJson()).toList(),
    if (clientMessageId != null && clientMessageId.isNotEmpty)
      'clientMessageId': clientMessageId,
  };
}

class ChatRepositoryImpl
    implements AgyAccountAwareChatRepository, CliAccountAwareChatRepository {
  // Giữ tham số gateway để tương thích DI; không còn đăng ký listener chung
  // `chat:stream` vì ChatView dùng `conversation:stream` theo room.
  ChatRepositoryImpl(SocketGateway _);

  @override
  Stream<ChatTurnStreamState> get chatStream => const Stream.empty();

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
    bool pmMode = false,
  }) => sendRemoteChatPromptWithAgyAccount(
    address: address,
    prompt: prompt,
    projectPath: projectPath,
    agyAccountId: null,
    pmMode: pmMode,
    conversationId: conversationId,
    agentName: agentName,
    model: model,
    images: images,
    clientMessageId: clientMessageId,
  );

  @override
  Future<ChatSendResult> sendRemoteChatPromptWithAgyAccount({
    required String address,
    required String prompt,
    required String projectPath,
    required String? agyAccountId,
    String? conversationId,
    String? agentName,
    String? model,
    List<ChatImageAttachment> images = const [],
    String? clientMessageId,
    bool pmMode = false,
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      // Ảnh base64 làm body lớn hơn nhiều, nên cho thời gian gửi lâu hơn khi có ảnh
      final sendTimeout = Duration(seconds: images.isEmpty ? 15 : 90);
      final reply = await httpRequest(
        'POST',
        Uri.parse('$baseUrl/api/chat/send'),
        json: buildChatSendPayload(
          prompt: prompt,
          projectPath: projectPath,
          conversationId: conversationId,
          agentName: agentName,
          model: model,
          images: images,
          clientMessageId: clientMessageId,
          agyAccountId: agyAccountId,
          pmMode: pmMode,
        ),
        timeout: sendTimeout,
      );
      return _parseSendReply(
        reply,
        fallbackProjectPath: projectPath,
        fallbackClientMessageId: clientMessageId ?? '',
      );
    } on TimeoutException {
      return ChatSendResult(
        ok: false,
        conversationId: '',
        projectPath: projectPath,
        clientMessageId: clientMessageId ?? '',
        status: ChatSendStatus.unknown,
        error: 'Hết thời gian chờ phản hồi từ máy chủ',
      );
    } catch (e) {
      return ChatSendResult(
        ok: false,
        conversationId: '',
        projectPath: projectPath,
        clientMessageId: clientMessageId ?? '',
        status: ChatSendStatus.unknown,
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
  }) => sendHandoffPromptWithAgyAccount(
    address: address,
    conversationId: conversationId,
    prompt: prompt,
    projectPath: projectPath,
    model: model,
    agyAccountId: '',
    agentName: agentName,
    images: images,
    clientMessageId: clientMessageId,
  );

  @override
  Future<ChatSendResult> sendHandoffPromptWithAgyAccount({
    required String address,
    required String conversationId,
    required String prompt,
    required String projectPath,
    required String model,
    required String agyAccountId,
    String? agentName,
    List<ChatImageAttachment> images = const [],
    String? clientMessageId,
  }) => _postHandoff(
    address: address,
    conversationId: conversationId,
    prompt: prompt,
    projectPath: projectPath,
    model: model,
    agentName: agentName,
    images: images,
    clientMessageId: clientMessageId,
    agyAccountId: agyAccountId,
  );

  /// Bàn giao kèm `accountId` của conversation đích (`main` = tài khoản chính, `sb-...` = sandbox) cho
  /// Claude/Codex. Thiếu tài khoản thì body không có trường `accountId`.
  @override
  Future<ChatSendResult> sendHandoffPromptWithCliAccount({
    required String address,
    required String conversationId,
    required String prompt,
    required String projectPath,
    required String model,
    required String accountId,
    String? agentName,
    List<ChatImageAttachment> images = const [],
    String? clientMessageId,
  }) => _postHandoff(
    address: address,
    conversationId: conversationId,
    prompt: prompt,
    projectPath: projectPath,
    model: model,
    agentName: agentName,
    images: images,
    clientMessageId: clientMessageId,
    accountId: accountId,
  );

  Future<ChatSendResult> _postHandoff({
    required String address,
    required String conversationId,
    required String prompt,
    required String projectPath,
    required String model,
    String? agentName,
    List<ChatImageAttachment> images = const [],
    String? clientMessageId,
    String agyAccountId = '',
    String? accountId,
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final reply = await httpRequest(
        'POST',
        Uri.parse('$baseUrl/api/chat/handoff'),
        json: buildHandoffPayload(
          conversationId: conversationId,
          prompt: prompt,
          projectPath: projectPath,
          model: model,
          agentName: agentName,
          images: images,
          clientMessageId: clientMessageId,
          agyAccountId: agyAccountId,
          accountId: accountId,
        ),
        timeout: const Duration(seconds: 90),
      );
      return _parseSendReply(
        reply,
        fallbackProjectPath: projectPath,
        fallbackClientMessageId: clientMessageId ?? '',
      );
    } on TimeoutException {
      return ChatSendResult(
        ok: false,
        conversationId: '',
        projectPath: projectPath,
        clientMessageId: clientMessageId ?? '',
        status: ChatSendStatus.unknown,
        error: 'Hết thời gian chờ phản hồi từ máy chủ',
      );
    } catch (e) {
      return ChatSendResult(
        ok: false,
        conversationId: '',
        projectPath: projectPath,
        clientMessageId: clientMessageId ?? '',
        status: ChatSendStatus.unknown,
        error: '$e',
      );
    }
  }

  /// Tra cứu trạng thái gửi tin theo `clientMessageId` qua
  /// `GET /api/chat/message-status?clientMessageId=...`.
  @override
  Future<ChatSendResult> fetchMessageStatus({
    required String address,
    required String clientMessageId,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final cleanId = clientMessageId.trim();
    if (cleanId.isEmpty) {
      return const ChatSendResult(
        ok: false,
        conversationId: '',
        projectPath: '',
        status: ChatSendStatus.failed,
        error: 'Thiếu clientMessageId',
      );
    }
    final baseUrl = normalizeBaseUrl(address);
    try {
      final uri = Uri.parse('$baseUrl/api/chat/message-status')
          .replace(queryParameters: {'clientMessageId': cleanId});
      final reply = await httpRequest('GET', uri, timeout: timeout);
      return _parseSendReply(
        reply,
        fallbackProjectPath: '',
        fallbackClientMessageId: cleanId,
      );
    } on TimeoutException {
      return ChatSendResult(
        ok: false,
        conversationId: '',
        projectPath: '',
        clientMessageId: cleanId,
        status: ChatSendStatus.unknown,
        error: 'Hết thời gian chờ kiểm tra trạng thái gửi',
      );
    } catch (e) {
      return ChatSendResult(
        ok: false,
        conversationId: '',
        projectPath: '',
        clientMessageId: cleanId,
        status: ChatSendStatus.unknown,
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

/// Đọc phản hồi từ `POST /api/chat/send`, `POST /api/chat/handoff`, hoặc `GET /api/chat/message-status`.
///
/// Khi thân không phải JSON hợp lệ hoặc lỗi máy chủ 5xx mà thiếu `status`, luôn coi là `unknown`
/// để tránh client tự coi là lỗi chắc chắn và gửi lặp.
ChatSendResult _parseSendReply(
  HttpReply reply, {
  required String fallbackProjectPath,
  required String fallbackClientMessageId,
}) {
  final body = _decodeJsonOrNull(reply.text);
  if (body is Map) {
    return ChatSendResult.fromJson(
      Map<String, dynamic>.from(body),
      fallbackProjectPath: fallbackProjectPath,
      fallbackClientMessageId: fallbackClientMessageId,
      httpStatus: reply.status,
    );
  }
  final isUncertain = reply.status >= 500 || reply.status == 200;
  return ChatSendResult(
    ok: false,
    conversationId: '',
    projectPath: fallbackProjectPath,
    clientMessageId: fallbackClientMessageId,
    status: isUncertain ? ChatSendStatus.unknown : ChatSendStatus.failed,
    error: 'HTTP ${reply.status}',
  );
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
