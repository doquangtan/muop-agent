import 'dart:math';

import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Trạng thái của một tin nhắn vừa gửi từ app
enum OutgoingStatus { sending, sent, failed }

/// Tin nhắn của người dùng hiện NGAY trên khung chat trước khi máy chủ xác nhận.
///
/// - `sending`: đang gửi, hiện animation.
/// - `sent`: máy chủ đã nhận; giữ nguyên trên khung chat đến khi lịch sử trên máy chủ có tin khớp.
/// - `failed`: chưa gửi được; có nút thử lại (gửi lại cùng [id], máy chủ không chạy lượt trùng) và huỷ.
class OutgoingMessage {
  const OutgoingMessage({
    required this.id,
    required this.text,
    required this.images,
    required this.targetKey,
    required this.projectPath,
    required this.model,
    required this.agentName,
    required this.baselineCount,
    required this.createdAt,
    this.status = OutgoingStatus.sending,
    this.error = '',
    this.conversationId = '',
    this.delivery = '',
  });

  /// Mã phía app, gửi kèm mỗi lần gửi (kể cả thử lại) để máy chủ không tạo lượt trùng
  final String id;
  final String text;
  final List<ChatImageAttachment> images;

  /// Khóa stream nơi tin được đưa vào: id conversation, hoặc `pending_optimistic` khi chưa có conversation
  final String targetKey;
  final String projectPath;
  final String model;
  final String agentName;

  /// Số bước người dùng khớp nội dung này đã có trên máy chủ lúc gửi. Tin được coi là đã khớp
  /// khi số bước khớp vượt mốc này (xử lý đúng các tin trùng nội dung).
  final int baselineCount;
  final DateTime createdAt;
  final OutgoingStatus status;
  final String error;
  final String conversationId;

  /// Hàng máy chủ đã nhận tin vào khi gửi: `steer`, `followUp`, hoặc rỗng (xem [ChatSendResult.delivery])
  final String delivery;

  int get imageCount => images.length;

  OutgoingMessage copyWith({
    String? targetKey,
    OutgoingStatus? status,
    String? error,
    String? conversationId,
    String? delivery,
  }) {
    return OutgoingMessage(
      id: id,
      text: text,
      images: images,
      targetKey: targetKey ?? this.targetKey,
      projectPath: projectPath,
      model: model,
      agentName: agentName,
      baselineCount: baselineCount,
      createdAt: createdAt,
      status: status ?? this.status,
      error: error ?? this.error,
      conversationId: conversationId ?? this.conversationId,
      delivery: delivery ?? this.delivery,
    );
  }
}

/// Mã ngẫu nhiên cho mỗi tin nhắn gửi đi (đủ duy nhất trong một app)
String newOutgoingId() {
  final rnd = Random.secure();
  final salt = List.generate(
    4,
    (_) => rnd.nextInt(1 << 16).toRadixString(36),
  ).join();
  return '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}-$salt';
}

/// Nội dung đã chuẩn hóa để so khớp: bỏ khoảng trắng thừa ở hai đầu và gộp khoảng trắng liên tiếp
String normalizeOutgoingText(String raw) =>
    raw.trim().replaceAll(RegExp(r'\s+'), ' ');

/// Máy chủ ghi câu này khi tin chỉ có ảnh (xem `DEFAULT_IMAGE_PROMPT` ở server)
const String kDefaultImagePrompt = 'Hãy mô tả các ảnh đính kèm.';

/// Tin đã gửi thành công nhưng không còn khớp bước nào trên máy chủ quá lâu thì không hiện nữa
/// (lịch sử trên máy chủ đã có). Đây là lớp phòng vệ khi so khớp nội dung không khớp hoàn toàn.
const Duration kSentOutgoingKeep = Duration(minutes: 10);

/// Số bước người dùng trong [steps] có nội dung khớp với [text]
int countMatchingUserSteps(String text, Iterable<AgentStep> steps) {
  final want = normalizeOutgoingText(text.isEmpty ? kDefaultImagePrompt : text);
  var count = 0;
  for (final step in steps) {
    if (step.type == 'USER_INPUT' &&
        normalizeOutgoingText(step.content) == want) {
      count++;
    }
  }
  return count;
}

/// Tin cần hiển thị trên khung chat: đang gửi, lỗi, hoặc đã gửi nhưng máy chủ chưa có tin khớp
/// (và chưa quá [kSentOutgoingKeep]). Giữ thứ tự gửi.
List<OutgoingMessage> visibleOutgoing(
  List<OutgoingMessage> messages,
  Iterable<AgentStep> steps,
  DateTime now,
) {
  final stepList = steps is List<AgentStep> ? steps : steps.toList();
  return messages.where((m) {
    if (m.status != OutgoingStatus.sent) return true;
    if (now.difference(m.createdAt) > kSentOutgoingKeep) return false;
    final matched = countMatchingUserSteps(m.text, stepList) > m.baselineCount;
    return !matched;
  }).toList();
}
