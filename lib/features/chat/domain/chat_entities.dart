import 'dart:convert';
import 'dart:typed_data';

/// Giới hạn đính kèm cho mỗi tin nhắn, khớp với server (`server/src/chat/attachments.rs`).
const int kMaxChatAttachments = 10;
const int kMaxChatImages = 6;
const int kMaxChatAttachmentBytes = 20 * 1024 * 1024;

const Set<String> _kSupportedImageMimes = {
  'image/png',
  'image/jpeg',
  'image/jpg',
  'image/webp',
};

const Map<String, String> _kExtensionMimeMap = {
  'png': 'image/png',
  'jpg': 'image/jpeg',
  'jpeg': 'image/jpeg',
  'webp': 'image/webp',
  'gif': 'image/gif',
  'svg': 'image/svg+xml',
  'bmp': 'image/bmp',
  'ico': 'image/x-icon',
  'heic': 'image/heic',
  'pdf': 'application/pdf',
  'txt': 'text/plain',
  'log': 'text/plain',
  'md': 'text/markdown',
  'markdown': 'text/markdown',
  'json': 'application/json',
  'yaml': 'application/x-yaml',
  'yml': 'application/x-yaml',
  'xml': 'application/xml',
  'html': 'text/html',
  'htm': 'text/html',
  'css': 'text/css',
  'csv': 'text/csv',
  'tsv': 'text/tab-separated-values',
  'dart': 'text/x-dart',
  'rs': 'text/x-rust',
  'go': 'text/x-go',
  'py': 'text/x-python',
  'js': 'text/javascript',
  'mjs': 'text/javascript',
  'cjs': 'text/javascript',
  'ts': 'text/typescript',
  'tsx': 'text/typescript',
  'jsx': 'text/jsx',
  'sh': 'text/x-shellscript',
  'bash': 'text/x-shellscript',
  'zsh': 'text/x-shellscript',
  'sql': 'application/sql',
  'toml': 'application/toml',
  'c': 'text/x-c',
  'h': 'text/x-c',
  'cpp': 'text/x-c++',
  'hpp': 'text/x-c++',
  'cc': 'text/x-c++',
  'java': 'text/x-java-source',
  'kt': 'text/x-kotlin',
  'swift': 'text/x-swift',
  'rb': 'text/x-ruby',
  'php': 'text/x-php',
  'zip': 'application/zip',
  'gz': 'application/gzip',
  'gzip': 'application/gzip',
  'tar': 'application/x-tar',
  '7z': 'application/x-7z-compressed',
  'rar': 'application/vnd.rar',
  'doc': 'application/msword',
  'docx':
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  'xls': 'application/vnd.ms-excel',
  'xlsx': 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  'ppt': 'application/vnd.ms-powerpoint',
  'pptx':
      'application/vnd.openxmlformats-officedocument.presentationml.presentation',
  'mp3': 'audio/mpeg',
  'wav': 'audio/wav',
  'mp4': 'video/mp4',
  'webm': 'video/webm',
};

/// `true` khi MIME thuộc nhóm ảnh được hỗ trợ hiển thị trực tiếp (PNG, JPEG, WebP).
bool isSupportedChatImageMime(String mimeType) {
  final normalized = mimeType.trim().toLowerCase().split(';').first.trim();
  return normalized.startsWith('image/') &&
      _kSupportedImageMimes.contains(normalized);
}

/// Đoán MIME theo đuôi tệp; không nhận ra thì dùng [fallbackMimeType] hoặc `application/octet-stream`.
String guessAttachmentMimeType(String filename, {String? fallbackMimeType}) {
  final normalizedPath = filename.replaceAll('\\', '/');
  final slash = normalizedPath.lastIndexOf('/');
  final base = slash >= 0 ? normalizedPath.substring(slash + 1) : normalizedPath;
  final dot = base.lastIndexOf('.');
  if (dot > 0 && dot < base.length - 1) {
    final ext = base.substring(dot + 1).toLowerCase();
    final mapped = _kExtensionMimeMap[ext];
    if (mapped != null) return mapped;
  }
  final fallback = fallbackMimeType?.trim().toLowerCase() ?? '';
  if (fallback.isNotEmpty) return fallback;
  return 'application/octet-stream';
}

/// Định dạng dung lượng tệp gọn dễ đọc (B, KB, MB).
String formatAttachmentSize(int bytes) {
  if (bytes <= 0) return '0 B';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    final kb = bytes / 1024;
    return kb < 10 ? '${kb.toStringAsFixed(1)} KB' : '${kb.round()} KB';
  }
  final mb = bytes / (1024 * 1024);
  return '${mb.toStringAsFixed(1)} MB';
}

/// Tệp hoặc ảnh người dùng chọn/dán/thả để đính kèm vào tin nhắn (chưa gửi).
/// Server kiểm tra và phân loại lại theo nội dung thật; giữ nguyên wire format `toJson`.
class ChatImageAttachment {
  const ChatImageAttachment({
    required this.name,
    required this.mimeType,
    required this.bytes,
  });

  final String name;
  final String mimeType;
  final Uint8List bytes;

  /// `true` nếu là ảnh PNG, JPEG hoặc WebP.
  bool get isImage => isSupportedChatImageMime(mimeType);

  /// Nhãn dung lượng tệp (vd. `12 KB`, `1.4 MB`).
  String get sizeLabel => formatAttachmentSize(bytes.length);

  Map<String, dynamic> toJson() => {
    'name': name,
    'mimeType': mimeType,
    'dataBase64': base64Encode(bytes),
  };
}

/// Trạng thái xác nhận gửi hoặc tra cứu tin nhắn từ máy chủ (`POST /api/chat/send`,
/// `POST /api/chat/handoff`, `GET /api/chat/message-status`).
///
/// - `accepted`: máy chủ xác nhận đã nhận tin (có thể vẫn đang chờ `conversationId`/`rootId`).
/// - `pending`: máy chủ đang xử lý hoặc chưa có kết quả cuối, chỉ được tra cứu lại.
/// - `failed`: lỗi xác định, tin chưa chạy hoặc bị từ chối an toàn; được phép giữ để thử lại cùng mã.
/// - `unknown`: timeout, mất phản hồi, hoặc máy chủ chưa xác định được; chỉ được tra cứu lại.
enum ChatSendStatus {
  accepted,
  pending,
  failed,
  unknown;

  static ChatSendStatus fromWire(
    Object? raw, {
    required bool ok,
    bool fallbackUnknown = false,
  }) {
    final value = '${raw ?? ''}'.trim();
    switch (value) {
      case 'accepted':
        return ChatSendStatus.accepted;
      case 'pending':
        return ChatSendStatus.pending;
      case 'failed':
        return ChatSendStatus.failed;
      case 'unknown':
        return ChatSendStatus.unknown;
    }
    if (ok) return ChatSendStatus.accepted;
    return fallbackUnknown ? ChatSendStatus.unknown : ChatSendStatus.failed;
  }

  String get wireValue => name;
}

class ChatSendResult {
  const ChatSendResult({
    required this.ok,
    required this.conversationId,
    required this.projectPath,
    this.error = '',
    this.errorCode = '',
    this.pmLocked = false,
    this.source = '',
    this.delivery = '',
    this.clientMessageId = '',
    this.rootId = '',
    this._status,
  });

  final bool ok;
  final String conversationId;
  final String projectPath;
  final String error;

  /// Mã lỗi ổn định từ máy chủ (vd. `pmLocked`, `clientMessageConflict`).
  final String errorCode;

  /// `true` khi máy chủ từ chối gửi vì kế hoạch PM của chuỗi đang chạy.
  final bool pmLocked;

  /// Provider đã xử lý lượt chat: `claude-cli`, `agy`, `codex` (hoặc `codex-cli`)
  final String source;

  /// Cách tin được nhận khi lượt đang chạy: `steer` (chèn vào lượt hiện tại), `followUp` (xếp hàng
  /// gửi sau khi lượt hiện tại kết thúc), hoặc rỗng khi tin bắt đầu một lượt mới
  final String delivery;

  /// Mã tin do app cấp, được máy chủ trả lại để đối chiếu đúng ý định gửi (kể cả khi mất ACK)
  final String clientMessageId;

  /// ID conversation gốc dùng để vào room `conversation:{rootId}`
  final String rootId;

  final ChatSendStatus? _status;

  /// Trạng thái xác nhận của tin. Khi máy chủ cũ chưa trả trường `status`, suy từ `ok`.
  ChatSendStatus get status =>
      _status ?? (ok ? ChatSendStatus.accepted : ChatSendStatus.failed);

  /// Room đích ưu tiên `rootId`, dự phòng `conversationId`.
  String get effectiveRoomId => rootId.isNotEmpty ? rootId : conversationId;

  /// Máy chủ đã xác nhận nhận tin: xóa widget tạm ngay, kể cả khi chưa có ID room.
  bool get isAccepted => status == ChatSendStatus.accepted;

  /// Lỗi xác định: chỉ trường hợp này mới giữ widget lỗi kèm nút "Thử lại".
  bool get isDefinitiveFailure => status == ChatSendStatus.failed;

  /// Chưa rõ kết quả (`pending`/`unknown`): chỉ được tra cứu lại, không tự gửi lặp.
  bool get needsStatusLookup =>
      status == ChatSendStatus.pending || status == ChatSendStatus.unknown;

  /// Đã nhận tin nhưng máy chủ chưa trả ID room.
  bool get isWaitingForRoomId => isAccepted && effectiveRoomId.isEmpty;

  Map<String, dynamic> toJson() => {
    'ok': ok,
    'status': status.wireValue,
    'clientMessageId': clientMessageId,
    'conversationId': conversationId,
    'rootId': rootId,
    'projectPath': projectPath,
    'source': source,
    'delivery': delivery,
    'error': error,
    if (errorCode.isNotEmpty) 'errorCode': errorCode,
    if (pmLocked) 'pmLocked': pmLocked,
  };

  factory ChatSendResult.fromJson(
    Map<String, dynamic> map, {
    String fallbackProjectPath = '',
    String fallbackClientMessageId = '',
    int httpStatus = 200,
  }) {
    final ok = map['ok'] == true;
    final isHttpOk = httpStatus >= 200 && httpStatus < 300;
    final status = ChatSendStatus.fromWire(
      map['status'],
      ok: isHttpOk && ok,
      fallbackUnknown: httpStatus >= 500,
    );
    final rawError = '${map['error'] ?? ''}';
    final errorCode = '${map['errorCode'] ?? ''}'.trim();
    final pmLocked = map['pmLocked'] == true || errorCode == 'pmLocked';
    final error = rawError.isNotEmpty
        ? rawError
        : (status == ChatSendStatus.failed && !isHttpOk
              ? 'HTTP $httpStatus'
              : '');
    final rawClientId = '${map['clientMessageId'] ?? ''}'.trim();
    return ChatSendResult(
      ok: ok,
      conversationId: '${map['conversationId'] ?? ''}'.trim(),
      rootId: '${map['rootId'] ?? ''}'.trim(),
      clientMessageId: rawClientId.isNotEmpty
          ? rawClientId
          : fallbackClientMessageId.trim(),
      projectPath: '${map['projectPath'] ?? fallbackProjectPath}',
      error: error,
      errorCode: errorCode,
      pmLocked: pmLocked,
      source: '${map['source'] ?? ''}'.trim(),
      delivery: '${map['delivery'] ?? ''}'.trim(),
      status: status,
    );
  }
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
