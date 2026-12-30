import 'dart:math';

import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/sessions/domain/step_merge.dart';

/// Trạng thái của bong bóng tin nhắn tạm trong danh sách chat.
///
/// Theo mục 5 của kế hoạch đồng bộ ChatView:
/// - `sending`: vừa bấm gửi, hiện "Đang gửi…" và khóa bấm đúp ngay khung hình đầu.
/// - `sent`: đã được máy chủ nhận, chờ bước USER_INPUT thay thế.
/// - `failed`: máy chủ xác nhận gửi thất bại; giữ nội dung, ảnh và nút "Thử lại" dùng lại [OutgoingMessage.id].
///
/// Trạng thái `pending`/`unknown` (timeout hoặc mất ACK) được tách sang [OutgoingReconciliation].
enum OutgoingStatus { sending, sent, failed }

/// Tin nhắn tạm của người dùng hiện trên khung chat trong lúc đang gửi hoặc khi gửi lỗi xác định.
class OutgoingMessage {
  const OutgoingMessage({
    required this.id,
    required this.text,
    required this.images,
    required this.targetKey,
    required this.projectPath,
    required this.model,
    required this.agentName,
    required this.createdAt,
    this.status = OutgoingStatus.sending,
    this.afterStepKey = '',
    this.error = '',
    this.conversationId = '',
    this.rootId = '',
    this.delivery = '',
    this.draftId = '',
    this.serverAddress = '',
    this.agyAccountId = '',
    this.pmMode = false,
  });

  /// Mã phía app (`clientMessageId`), gửi kèm mỗi lần gửi và thử lại để máy chủ không tạo lượt trùng.
  final String id;
  final String text;
  final List<ChatImageAttachment> images;

  /// Khóa vùng hiển thị tin tạm: `rootId`/`conversationId` của room hoặc `draftId` của chat mới.
  final String targetKey;
  final String projectPath;
  final String model;
  final String agentName;
  final DateTime createdAt;
  final OutgoingStatus status;

  /// Bước cuối trước khi gửi, để tránh nhận nhầm lịch sử cũ khi bước người dùng thiếu clientMessageId.
  final String afterStepKey;
  final String error;
  final String conversationId;
  final String rootId;

  /// Hàng máy chủ đã nhận tin vào khi gửi: `steer`, `followUp`, hoặc rỗng (xem [ChatSendResult.delivery]).
  final String delivery;

  /// Mã bản nháp riêng của phiên chat mới (rỗng nếu gửi vào hội thoại đã có ID).
  final String draftId;

  /// Địa chỉ máy chủ đang gửi (dùng để phân biệt cùng mã giữa nhiều máy).
  final String serverAddress;

  /// Tài khoản agy sandbox đã chọn cho lượt đầu của chat mới (rỗng = tài khoản chính); dùng lại khi thử lại.
  final String agyAccountId;

  /// Lượt đầu của chat mới bật PM Mode (gửi `pmMode: true`); gửi lại giữ nguyên.
  final bool pmMode;

  int get imageCount => images.length;

  int get imageAttachmentCount => images.where((a) => a.isImage).length;

  int get fileAttachmentCount => images.where((a) => !a.isImage).length;

  List<ChatImageAttachment> get imageAttachments =>
      images.where((a) => a.isImage).toList(growable: false);

  List<ChatImageAttachment> get fileAttachments =>
      images.where((a) => !a.isImage).toList(growable: false);

  /// Room đích ưu tiên `rootId`, dự phòng `conversationId`.
  String get effectiveRoomId => rootId.isNotEmpty ? rootId : conversationId;

  OutgoingMessage copyWith({
    String? targetKey,
    OutgoingStatus? status,
    String? afterStepKey,
    String? error,
    String? conversationId,
    String? rootId,
    String? delivery,
    String? draftId,
    String? serverAddress,
  }) {
    return OutgoingMessage(
      id: id,
      text: text,
      images: images,
      targetKey: targetKey ?? this.targetKey,
      projectPath: projectPath,
      model: model,
      agentName: agentName,
      createdAt: createdAt,
      status: status ?? this.status,
      afterStepKey: afterStepKey ?? this.afterStepKey,
      error: error ?? this.error,
      conversationId: conversationId ?? this.conversationId,
      rootId: rootId ?? this.rootId,
      delivery: delivery ?? this.delivery,
      draftId: draftId ?? this.draftId,
      serverAddress: serverAddress ?? this.serverAddress,
      agyAccountId: agyAccountId,
      pmMode: pmMode,
    );
  }
}

/// Dữ liệu giữ ngoài danh sách chat khi kết quả gửi chưa rõ (`pending` hoặc `unknown`).
///
/// Không render thành bong bóng lịch sử. Chỉ dùng để đối soát qua `GET /api/chat/message-status`
/// và khôi phục lại bong bóng lỗi (kèm nội dung và ảnh) nếu máy chủ xác nhận `failed`.
class OutgoingReconciliation {
  const OutgoingReconciliation({
    required this.message,
    required this.status,
    required this.updatedAt,
    this.error = '',
  });

  final OutgoingMessage message;
  final ChatSendStatus status;
  final DateTime updatedAt;
  final String error;

  String get id => message.id;
  String get targetKey => message.targetKey;
  String get draftId => message.draftId;
  String get serverAddress => message.serverAddress;

  /// Nhãn ngắn tiếng Việt hiển thị trên thanh trạng thái.
  String get statusLabel {
    if (status == ChatSendStatus.unknown && error.isNotEmpty) {
      return 'Chưa xác định được trạng thái gửi: $error';
    }
    if (status == ChatSendStatus.unknown) {
      return 'Chưa xác định được trạng thái gửi';
    }
    return 'Đang kiểm tra trạng thái gửi…';
  }

  OutgoingReconciliation copyWith({
    OutgoingMessage? message,
    ChatSendStatus? status,
    DateTime? updatedAt,
    String? error,
  }) {
    return OutgoingReconciliation(
      message: message ?? this.message,
      status: status ?? this.status,
      updatedAt: updatedAt ?? this.updatedAt,
      error: error ?? this.error,
    );
  }
}

/// Trạng thái dùng chung quản lý bong bóng gửi tạm, bản ghi đối soát và khóa chống gửi lặp theo ID.
class OutgoingDispatchState {
  const OutgoingDispatchState({
    this.visibleByKey = const {},
    this.unconfirmedById = const {},
    this.settledIds = const {},
    this.inFlightIds = const {},
    this.claimedStepKeys = const {},
  });

  /// Chỉ chứa tin `sending`, `sent` hoặc `failed`, khóa theo `targetKey`.
  final Map<String, List<OutgoingMessage>> visibleByKey;

  /// Bản ghi `pending`/`unknown` tách hẳn khỏi danh sách bong bóng chat, khóa theo `clientMessageId`.
  final Map<String, OutgoingReconciliation> unconfirmedById;

  /// Các `clientMessageId` đã chốt (server `accepted` hoặc bước thật đã tới qua socket).
  /// Giữ độc lập với vòng đời widget để ACK đến trễ không dựng lại bong bóng tạm.
  final Set<String> settledIds;

  /// Các `clientMessageId` đang có lệnh gửi chạy, chặn bấm đúp ngay khung hình đầu.
  final Set<String> inFlightIds;

  /// Các bước `USER_INPUT` không có `clientMessageId` đã được dùng để chốt một tin tạm
  /// (khóa theo `roomId|stepKey`), tránh một bước làm mất hai tin giống nhau gửi kế tiếp.
  final Set<String> claimedStepKeys;

  List<OutgoingMessage> visibleFor(String targetKey) =>
      visibleByKey[targetKey] ?? const [];

  List<OutgoingReconciliation> unconfirmedFor(String targetKey) =>
      unconfirmedById.values
          .where((r) => r.targetKey == targetKey)
          .toList(growable: false);

  bool hasPendingCheckFor(String targetKey) =>
      unconfirmedById.values.any((r) => r.targetKey == targetKey);

  bool isBlockedFromSubmit(String clientMessageId) =>
      inFlightIds.contains(clientMessageId) ||
      settledIds.contains(clientMessageId);

  OutgoingMessage? findVisibleById(String clientMessageId) {
    for (final list in visibleByKey.values) {
      for (final message in list) {
        if (message.id == clientMessageId) return message;
      }
    }
    return null;
  }

  bool containsId(String clientMessageId) =>
      findVisibleById(clientMessageId) != null ||
      unconfirmedById.containsKey(clientMessageId);
}

/// Mã ngẫu nhiên cho mỗi tin nhắn gửi đi (đủ duy nhất trong một app).
String newOutgoingId() {
  final rnd = Random.secure();
  final salt = List.generate(
    4,
    (_) => rnd.nextInt(1 << 16).toRadixString(36),
  ).join();
  return '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}-$salt';
}

/// Bắt đầu gửi một tin mới theo `message.id`.
///
/// Chặn bấm đúp nếu cùng mã đang chạy hoặc đã được chốt (`accepted` / socket đến trước).
OutgoingDispatchState startOutgoing(
  OutgoingDispatchState state,
  OutgoingMessage message,
) {
  final id = message.id.trim();
  if (id.isEmpty || state.isBlockedFromSubmit(id)) return state;

  final sending = message.copyWith(status: OutgoingStatus.sending, error: '');
  final nextVisible = _removeVisibleId(state.visibleByKey, id);
  final existing = nextVisible[sending.targetKey] ?? const <OutgoingMessage>[];
  nextVisible[sending.targetKey] = [...existing, sending];

  final nextUnconfirmed = Map<String, OutgoingReconciliation>.from(
    state.unconfirmedById,
  )..remove(id);

  return OutgoingDispatchState(
    visibleByKey: nextVisible,
    unconfirmedById: nextUnconfirmed,
    settledIds: state.settledIds,
    inFlightIds: {...state.inFlightIds, id},
    claimedStepKeys: state.claimedStepKeys,
  );
}

/// Thử lại một tin lỗi xác định, giữ nguyên `clientMessageId`, nội dung và ảnh.
///
/// Chỉ áp dụng khi tin hiện đang ở trạng thái [OutgoingStatus.failed]; không cho gửi lặp tin
/// `pending`/`unknown` hoặc tin đã chốt.
OutgoingDispatchState retryOutgoing(
  OutgoingDispatchState state,
  String clientMessageId, {
  String? afterStepKey,
}) {
  final id = clientMessageId.trim();
  if (id.isEmpty || state.isBlockedFromSubmit(id)) return state;

  final failed = state.findVisibleById(id);
  if (failed == null || failed.status != OutgoingStatus.failed) return state;

  final nextVisible = _replaceVisibleMessage(
    state.visibleByKey,
    failed.copyWith(
      status: OutgoingStatus.sending,
      error: '',
      afterStepKey: afterStepKey,
    ),
  );
  return OutgoingDispatchState(
    visibleByKey: nextVisible,
    unconfirmedById: state.unconfirmedById,
    settledIds: state.settledIds,
    inFlightIds: {...state.inFlightIds, id},
    claimedStepKeys: state.claimedStepKeys,
  );
}

/// Cập nhật trạng thái outgoing theo phản hồi của máy chủ (`send`, `handoff`, hoặc `message-status`).
///
/// - `accepted`: nếu widget đang hiện (`sending`) thì giữ lại ở trạng thái `sent` bên phía user
///   (chuyển `targetKey` sang `effectiveRoomId` nếu là tin đầu của chat mới) cho tới khi nhận
///   bước người dùng tương ứng, đồng thời xóa bản ghi đối soát và đánh dấu đã chốt.
///   Khi đối soát xác nhận gửi thành công, dùng lại nội dung còn giữ ở `unconfirmedById`.
/// - `failed`: giữ/khôi phục widget lỗi kèm nội dung, ảnh và nút "Thử lại" (dùng lại cùng mã).
/// - `pending`/`unknown`: gỡ widget tạm khỏi danh sách chat, giữ bản ghi đối soát ngoài danh sách.
/// - Nếu mã đã được chốt trước đó (ví dụ socket đến trước ACK), ACK trễ không dựng lại widget.
OutgoingDispatchState settleOutgoingByResult(
  OutgoingDispatchState state,
  ChatSendResult result, {
  String? clientMessageId,
  DateTime? now,
}) {
  final id = (clientMessageId ?? result.clientMessageId).trim();
  if (id.isEmpty) return state;

  // ACK lặp không được xóa tin sent đang chờ lịch sử hay dựng lại tin đã được thay thế.
  if (state.settledIds.contains(id)) return state;
  final nextInFlight = Set<String>.from(state.inFlightIds)..remove(id);

  switch (result.status) {
    case ChatSendStatus.accepted:
      final current =
          state.findVisibleById(id) ?? state.unconfirmedById[id]?.message;
      final nextUnconfirmed = Map<String, OutgoingReconciliation>.from(
        state.unconfirmedById,
      )..remove(id);
      if (current != null) {
        final roomId = result.effectiveRoomId;
        final sent = current.copyWith(
          targetKey: roomId.isNotEmpty ? roomId : current.targetKey,
          status: OutgoingStatus.sent,
          error: '',
          conversationId: result.conversationId.isNotEmpty
              ? result.conversationId
              : current.conversationId,
          rootId: result.rootId.isNotEmpty ? result.rootId : current.rootId,
          delivery: result.delivery.isNotEmpty
              ? result.delivery
              : current.delivery,
        );
        return OutgoingDispatchState(
          visibleByKey: _replaceVisibleMessage(state.visibleByKey, sent),
          unconfirmedById: nextUnconfirmed,
          settledIds: {...state.settledIds, id},
          inFlightIds: nextInFlight,
          claimedStepKeys: state.claimedStepKeys,
        );
      }
      return OutgoingDispatchState(
        visibleByKey: _removeVisibleId(state.visibleByKey, id),
        unconfirmedById: nextUnconfirmed,
        settledIds: {...state.settledIds, id},
        inFlightIds: nextInFlight,
        claimedStepKeys: state.claimedStepKeys,
      );

    case ChatSendStatus.failed:
      final source =
          state.findVisibleById(id) ?? state.unconfirmedById[id]?.message;
      final nextUnconfirmed = Map<String, OutgoingReconciliation>.from(
        state.unconfirmedById,
      )..remove(id);
      if (source == null) {
        return OutgoingDispatchState(
          visibleByKey: state.visibleByKey,
          unconfirmedById: nextUnconfirmed,
          settledIds: state.settledIds,
          inFlightIds: nextInFlight,
          claimedStepKeys: state.claimedStepKeys,
        );
      }
      final failed = source.copyWith(
        status: OutgoingStatus.failed,
        error: result.error,
        conversationId: result.conversationId.isNotEmpty
            ? result.conversationId
            : source.conversationId,
        rootId: result.rootId.isNotEmpty ? result.rootId : source.rootId,
        delivery: result.delivery.isNotEmpty
            ? result.delivery
            : source.delivery,
      );
      final nextVisible = _replaceVisibleMessage(state.visibleByKey, failed);
      return OutgoingDispatchState(
        visibleByKey: nextVisible,
        unconfirmedById: nextUnconfirmed,
        settledIds: state.settledIds,
        inFlightIds: nextInFlight,
        claimedStepKeys: state.claimedStepKeys,
      );

    case ChatSendStatus.pending:
    case ChatSendStatus.unknown:
      final existingRec = state.unconfirmedById[id];
      final source = state.findVisibleById(id) ?? existingRec?.message;
      final nextVisible = _removeVisibleId(state.visibleByKey, id);
      final nextUnconfirmed = Map<String, OutgoingReconciliation>.from(
        state.unconfirmedById,
      );
      if (source != null) {
        final updated = source.copyWith(
          conversationId: result.conversationId.isNotEmpty
              ? result.conversationId
              : source.conversationId,
          rootId: result.rootId.isNotEmpty ? result.rootId : source.rootId,
          delivery: result.delivery.isNotEmpty
              ? result.delivery
              : source.delivery,
        );
        nextUnconfirmed[id] = OutgoingReconciliation(
          message: updated,
          status: result.status,
          updatedAt: now ?? DateTime.now(),
          error: result.error,
        );
      }
      return OutgoingDispatchState(
        visibleByKey: nextVisible,
        unconfirmedById: nextUnconfirmed,
        settledIds: state.settledIds,
        inFlightIds: nextInFlight,
        claimedStepKeys: state.claimedStepKeys,
      );
  }
}

/// Gọi khi bước người dùng thật mang [clientMessageId] đến qua socket/sync trước phản hồi gửi.
///
/// Gỡ ngay widget tạm và bản ghi đối soát, đồng thời đánh dấu đã chốt để ACK muộn không tạo lại widget.
OutgoingDispatchState settleOutgoingFromSocket(
  OutgoingDispatchState state,
  String clientMessageId,
) {
  final id = clientMessageId.trim();
  if (id.isEmpty) return state;

  return OutgoingDispatchState(
    visibleByKey: _removeVisibleId(state.visibleByKey, id),
    unconfirmedById: Map<String, OutgoingReconciliation>.from(
      state.unconfirmedById,
    )..remove(id),
    settledIds: {...state.settledIds, id},
    inFlightIds: Set<String>.from(state.inFlightIds)..remove(id),
    claimedStepKeys: state.claimedStepKeys,
  );
}

/// Đối soát các tin còn lại sau khi đã ghép theo clientMessageId.
/// Một số bước (hoặc bước trùng trong cùng cửa sổ thời gian) không có mã tin.
/// Chỉ dùng bước người dùng mới trong đúng room, khớp nội dung và số ảnh.
/// Mỗi bước chỉ thay được đúng một tin đã gửi (lưu vĩnh viễn trong `claimedStepKeys`
/// để tin gửi sau hoặc còn đang `sending` không ghép nhầm vào bước đã thuộc tin trước).
OutgoingDispatchState reconcileUnlinkedOutgoing(
  OutgoingDispatchState state,
  String roomId,
  List<AgentStep> steps, {
  String? requestedId,
  bool turnEnded = false,
}) {
  if (roomId.isEmpty || state.visibleByKey.isEmpty) return state;
  var next = state;
  final claimed = Set<String>.from(state.claimedStepKeys);
  var claimedChanged = false;
  for (final key in {roomId, ?requestedId}) {
    for (final message in state.visibleFor(key)) {
      if (message.status != OutgoingStatus.sent) continue;
      // Steer có thể chỉ chèn chỉ dẫn vào lượt đang chạy, không sinh bước riêng.
      if (turnEnded && message.delivery == 'steer') {
        next = settleOutgoingFromSocket(next, message.id);
        continue;
      }
      final anchor = message.afterStepKey;
      final start = anchor.isEmpty
          ? 0
          : steps.lastIndexWhere((s) => stepKey(s) == anchor) + 1;
      if (start == 0 && anchor.isNotEmpty) continue;
      for (var i = start; i < steps.length; i++) {
        final step = steps[i];
        if (step.type != 'USER_INPUT' ||
            step.clientMessageId.isNotEmpty ||
            step.imageCount != message.imageAttachmentCount ||
            step.fileNames.length != message.fileAttachmentCount ||
            (message.text.trim().isNotEmpty &&
                step.content.trim() != message.text.trim())) {
          continue;
        }
        final scopedStepKey = '$roomId|${stepKey(step)}';
        if (claimed.add(scopedStepKey)) {
          claimedChanged = true;
          next = settleOutgoingFromSocket(next, message.id);
          break;
        }
      }
    }
  }
  if (!claimedChanged) return next;
  return OutgoingDispatchState(
    visibleByKey: next.visibleByKey,
    unconfirmedById: next.unconfirmedById,
    settledIds: next.settledIds,
    inFlightIds: next.inFlightIds,
    claimedStepKeys: claimed,
  );
}

/// Huỷ một bong bóng lỗi xác định (không gửi nữa).
OutgoingDispatchState cancelOutgoing(
  OutgoingDispatchState state,
  String clientMessageId,
) {
  final id = clientMessageId.trim();
  if (id.isEmpty) return state;

  final existing = state.findVisibleById(id);
  if (existing == null || existing.status != OutgoingStatus.failed) {
    return state;
  }
  return OutgoingDispatchState(
    visibleByKey: _removeVisibleId(state.visibleByKey, id),
    unconfirmedById: state.unconfirmedById,
    settledIds: state.settledIds,
    inFlightIds: state.inFlightIds,
    claimedStepKeys: state.claimedStepKeys,
  );
}

/// Xóa bản ghi đối soát tách ngoài danh sách chat khi người dùng chủ động bỏ hoặc khóa đã hết hạn.
OutgoingDispatchState removeUnconfirmedOutgoing(
  OutgoingDispatchState state,
  String clientMessageId,
) {
  final id = clientMessageId.trim();
  if (id.isEmpty || !state.unconfirmedById.containsKey(id)) return state;
  return OutgoingDispatchState(
    visibleByKey: state.visibleByKey,
    unconfirmedById: Map<String, OutgoingReconciliation>.from(
      state.unconfirmedById,
    )..remove(id),
    settledIds: state.settledIds,
    inFlightIds: state.inFlightIds,
    claimedStepKeys: state.claimedStepKeys,
  );
}

/// Tin tạm cần hiển thị trên khung chat: `sending`, `sent` và `failed`.
/// Tin `sending`/`failed` đã nằm trong [settledClientMessageIds] bị ẩn; tin `sent` được giữ hiển thị
/// cho tới khi bước người dùng tương ứng xuất hiện.
///
/// Không so khớp nội dung, không dùng `baselineCount`, và không ẩn `steer`
/// theo trạng thái lượt. Tham số [steps], [now], [turnRunning] được giữ để tương thích chữ ký gọi cũ.
List<OutgoingMessage> visibleOutgoing(
  List<OutgoingMessage> messages,
  Iterable<AgentStep> steps,
  DateTime now, {
  bool turnRunning = true,
  Set<String> settledClientMessageIds = const {},
}) {
  return messages.where((m) {
    if (m.status == OutgoingStatus.sent) return true;
    if (settledClientMessageIds.contains(m.id)) return false;
    return m.status == OutgoingStatus.sending ||
        m.status == OutgoingStatus.failed;
  }).toList();
}

Map<String, List<OutgoingMessage>> _removeVisibleId(
  Map<String, List<OutgoingMessage>> current,
  String id,
) {
  final next = <String, List<OutgoingMessage>>{};
  for (final entry in current.entries) {
    final filtered = entry.value.where((m) => m.id != id).toList();
    if (filtered.isNotEmpty) {
      next[entry.key] = filtered;
    }
  }
  return next;
}

Map<String, List<OutgoingMessage>> _replaceVisibleMessage(
  Map<String, List<OutgoingMessage>> current,
  OutgoingMessage replacement,
) {
  var replaced = false;
  final next = <String, List<OutgoingMessage>>{};
  for (final entry in current.entries) {
    final updated = <OutgoingMessage>[];
    for (final item in entry.value) {
      if (item.id == replacement.id) {
        if (entry.key == replacement.targetKey) {
          updated.add(replacement);
          replaced = true;
        }
      } else {
        updated.add(item);
      }
    }
    if (updated.isNotEmpty) {
      next[entry.key] = updated;
    }
  }
  if (!replaced) {
    final list = next[replacement.targetKey] ?? const <OutgoingMessage>[];
    next[replacement.targetKey] = [...list, replacement];
  }
  return next;
}
