import 'dart:convert';
import 'dart:typed_data';

/// Ảnh người dùng chọn để đính kèm vào tin nhắn (chưa gửi). Server kiểm tra lại nội dung thật của ảnh.
class ChatImageAttachment {
  const ChatImageAttachment({
    required this.name,
    required this.mimeType,
    required this.bytes,
  });

  final String name;
  final String mimeType;
  final Uint8List bytes;

  Map<String, dynamic> toJson() => {
        'name': name,
        'mimeType': mimeType,
        'dataBase64': base64Encode(bytes),
      };
}

class ChatSendResult {
  const ChatSendResult({
    required this.ok,
    required this.conversationId,
    required this.projectPath,
    this.error = '',
    this.source = '',
    this.delivery = '',
  });

  final bool ok;
  final String conversationId;
  final String projectPath;
  final String error;

  /// Provider đã xử lý lượt chat: `claude-cli`, `agy`, `codex` (hoặc `codex-cli`)
  final String source;

  /// Cách tin được nhận khi lượt đang chạy: `steer` (chèn vào lượt hiện tại), `followUp` (xếp hàng
  /// gửi sau khi lượt hiện tại kết thúc), hoặc rỗng khi tin bắt đầu một lượt mới
  final String delivery;
}

/// Yêu cầu dùng tool đang chờ người dùng cho phép hoặc từ chối (Claude `can_use_tool`, như extension Claude Code)
class PermissionRequest {
  const PermissionRequest({
    required this.requestId,
    required this.toolName,
    required this.input,
    required this.createdAt,
  });

  final String requestId;
  final String toolName;
  final Map<String, dynamic> input;
  final DateTime createdAt;

  /// Yêu cầu duyệt kế hoạch của Claude (`ExitPlanMode`): hiện thẻ kế hoạch thay cho thẻ quyền thường
  bool get isPlan => toolName == 'ExitPlanMode';

  /// Nội dung kế hoạch (markdown) gửi kèm `ExitPlanMode`
  String get planMarkdown => '${input['plan'] ?? ''}';

  /// Tóm tắt ngắn để người dùng biết tool làm gì: lệnh, đường dẫn tệp hoặc một trường đầu tiên có chữ
  String get summary {
    // Khóa của Claude (snake_case), của agy (PascalCase: CommandLine, Path), và của Codex (reason, grantRoot)
    for (final key in const [
      'command',
      'CommandLine',
      'file_path',
      'path',
      'Path',
      'grantRoot',
      'reason',
      'url',
      'pattern',
      'description',
    ]) {
      final value = input[key];
      if (value is String && value.trim().isNotEmpty) {
        return value.trim();
      }
    }
    if (input.isEmpty) return '';
    return input.entries
        .map((e) => '${e.key}: ${e.value}')
        .join(', ')
        .clipChars(240);
  }

  Map<String, dynamic> toJson() => {
    'requestId': requestId,
    'toolName': toolName,
    'input': input,
    'createdAt': createdAt.toIso8601String(),
  };

  factory PermissionRequest.fromJson(Map<String, dynamic> json) {
    final rawInput = json['input'];
    return PermissionRequest(
      requestId: '${json['requestId'] ?? ''}',
      toolName: '${json['toolName'] ?? ''}',
      input: rawInput is Map
          ? Map<String, dynamic>.from(rawInput)
          : <String, dynamic>{},
      createdAt:
          DateTime.tryParse('${json['createdAt'] ?? ''}') ?? DateTime.now(),
    );
  }
}

extension _ClipChars on String {
  String clipChars(int max) => length <= max ? this : '${substring(0, max)}…';
}

class ChatTurnStreamState {
  const ChatTurnStreamState({
    required this.conversationId,
    required this.projectPath,
    required this.userPrompt,
    required this.streamingText,
    required this.isRunning,
    required this.activeStepType,
    required this.startedAt,
    this.error = '',
    this.thinkingText = '',
    this.thinkingTokens = 0,
    this.awaitingAnswer = false,
    this.verificationUrl = '',
    this.permissionRequest,
    this.backgroundTasks = const [],
    this.provider = '',
    this.model = '',
  });

  /// Yêu cầu quyền dùng tool đang chờ người dùng (`null` khi không có)
  final PermissionRequest? permissionRequest;

  /// Tác vụ nền còn chạy. Khi lượt đã xong mà còn tác vụ, `activeStepType == 'background_wait'` và
  /// `isRunning == true` cho tới khi tác vụ xong và lượt tự sinh (CLI đánh thức model) trả lời xong.
  final List<BackgroundTask> backgroundTasks;

  final String conversationId;
  final String projectPath;
  final String userPrompt;
  final String streamingText;
  final bool isRunning;
  final String activeStepType;
  final DateTime startedAt;
  final String error;
  final String thinkingText;

  /// Số token suy nghĩ ước lượng của block thinking đang chạy (Claude 5.x không gửi chữ thinking)
  final int thinkingTokens;

  /// Lượt đang chờ người dùng trả lời câu hỏi (Claude `AskUserQuestion`). Máy chủ bật khi nhận
  /// yêu cầu hỏi và tắt khi đáp án được gửi vào tiến trình.
  final bool awaitingAnswer;

  /// URL xác minh tài khoản Google khi agy báo `VALIDATION_REQUIRED` (Verification Required)
  final String verificationUrl;

  /// Provider đang xử lý lượt (`claude-cli`, `agy`, `codex`, `codex-cli`, `peer:...`)
  final String provider;

  /// Model đang xử lý lượt
  final String model;

  bool get needsVerification =>
      verificationUrl.isNotEmpty || activeStepType == 'verification_required';

  ChatTurnStreamState copyWith({
    String? conversationId,
    String? projectPath,
    String? userPrompt,
    String? streamingText,
    bool? isRunning,
    String? activeStepType,
    DateTime? startedAt,
    String? error,
    String? thinkingText,
    int? thinkingTokens,
    bool? awaitingAnswer,
    String? verificationUrl,
    PermissionRequest? permissionRequest,
    bool clearPermissionRequest = false,
    List<BackgroundTask>? backgroundTasks,
    String? provider,
    String? model,
  }) {
    return ChatTurnStreamState(
      conversationId: conversationId ?? this.conversationId,
      projectPath: projectPath ?? this.projectPath,
      userPrompt: userPrompt ?? this.userPrompt,
      streamingText: streamingText ?? this.streamingText,
      isRunning: isRunning ?? this.isRunning,
      activeStepType: activeStepType ?? this.activeStepType,
      startedAt: startedAt ?? this.startedAt,
      error: error ?? this.error,
      thinkingText: thinkingText ?? this.thinkingText,
      thinkingTokens: thinkingTokens ?? this.thinkingTokens,
      awaitingAnswer: awaitingAnswer ?? this.awaitingAnswer,
      verificationUrl: verificationUrl ?? this.verificationUrl,
      permissionRequest: clearPermissionRequest
          ? null
          : (permissionRequest ?? this.permissionRequest),
      backgroundTasks: backgroundTasks ?? this.backgroundTasks,
      provider: provider ?? this.provider,
      model: model ?? this.model,
    );
  }

  Map<String, dynamic> toJson() => {
        'conversationId': conversationId,
        'projectPath': projectPath,
        'userPrompt': userPrompt,
        'streamingText': streamingText,
        'isRunning': isRunning,
        'activeStepType': activeStepType,
        'startedAt': startedAt.toIso8601String(),
        'error': error,
        'thinkingText': thinkingText,
        'thinkingTokens': thinkingTokens,
        'awaitingAnswer': awaitingAnswer,
        'verificationUrl': verificationUrl,
    'permissionRequest': permissionRequest?.toJson(),
    'backgroundTasks': backgroundTasks.map((t) => t.toJson()).toList(),
    if (provider.isNotEmpty) 'provider': provider,
    if (model.isNotEmpty) 'model': model,
      };

  factory ChatTurnStreamState.fromJson(Map<String, dynamic> json) {
    return ChatTurnStreamState(
      conversationId: '${json['conversationId'] ?? ''}',
      projectPath: '${json['projectPath'] ?? ''}',
      userPrompt: '${json['userPrompt'] ?? ''}',
      streamingText: '${json['streamingText'] ?? ''}',
      isRunning: json['isRunning'] == true,
      activeStepType: '${json['activeStepType'] ?? 'thinking'}',
      startedAt:
          DateTime.tryParse('${json['startedAt'] ?? ''}') ?? DateTime.now(),
      error: '${json['error'] ?? ''}',
      thinkingText: '${json['thinkingText'] ?? ''}',
      thinkingTokens: (json['thinkingTokens'] as num?)?.toInt() ?? 0,
      awaitingAnswer: json['awaitingAnswer'] == true,
      verificationUrl: '${json['verificationUrl'] ?? ''}',
      permissionRequest: json['permissionRequest'] is Map
          ? PermissionRequest.fromJson(
              Map<String, dynamic>.from(json['permissionRequest'] as Map),
            )
          : null,
      backgroundTasks: json['backgroundTasks'] is List
          ? (json['backgroundTasks'] as List)
                .whereType<Map>()
                .map(
                  (m) => BackgroundTask.fromJson(Map<String, dynamic>.from(m)),
                )
                .toList()
          : const [],
      provider: '${json['provider'] ?? ''}',
      model: '${json['model'] ?? ''}',
    );
  }
}

/// Một tác vụ nền đang chạy (lệnh `run_in_background`, lệnh dài bị CLI chuyển nền)
class BackgroundTask {
  const BackgroundTask({
    required this.id,
    required this.description,
    this.startedAt = '',
  });

  final String id;
  final String description;

  /// Thời điểm bắt đầu (RFC3339, UTC)
  final String startedAt;

  Map<String, dynamic> toJson() => {
    'id': id,
    'description': description,
    'startedAt': startedAt,
  };

  factory BackgroundTask.fromJson(Map<String, dynamic> json) {
    return BackgroundTask(
      id: '${json['id'] ?? ''}',
      description: '${json['description'] ?? ''}',
      startedAt: '${json['startedAt'] ?? ''}',
    );
  }
}
