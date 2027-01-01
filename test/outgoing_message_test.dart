import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/domain/outgoing_message.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/sessions/domain/step_merge.dart';

AgentStep _userStep(int index, String content) => AgentStep(
  stepIndex: index,
  source: 'USER_EXPLICIT',
  type: 'USER_INPUT',
  status: 'DONE',
  createdAt: DateTime(2026, 12, 23, 10, 0, index),
  content: content,
  thinking: '',
  toolCalls: const [],
  inputTokens: 0,
  outputTokens: 0,
  cacheReadTokens: 0,
  agentName: 'user',
  phase: AgentWorkflowPhase.contractDiscovery,
  vietnameseTitle: 'Người dùng',
  vietnameseDetail: '',
);

ChatImageAttachment _img(String name) => ChatImageAttachment(
  name: name,
  mimeType: 'image/png',
  bytes: Uint8List.fromList([1, 2, 3, 4]),
);

OutgoingMessage _msg(
  String text, {
  String? id,
  String targetKey = 'room-1',
  OutgoingStatus status = OutgoingStatus.sending,
  List<ChatImageAttachment> images = const [],
  String draftId = '',
}) => OutgoingMessage(
  id: id ?? newOutgoingId(),
  text: text,
  images: images,
  targetKey: targetKey,
  projectPath: '/p',
  model: 'agy:x',
  agentName: 'Coordinator',
  createdAt: DateTime(2026, 12, 23, 10, 0),
  status: status,
  draftId: draftId,
);

ChatSendResult _res(
  String clientMessageId, {
  required ChatSendStatus status,
  String conversationId = '',
  String rootId = '',
  String delivery = '',
  String error = '',
}) => ChatSendResult(
  ok: status == ChatSendStatus.accepted,
  status: status,
  clientMessageId: clientMessageId,
  conversationId: conversationId,
  rootId: rootId,
  projectPath: '/p',
  delivery: delivery,
  error: error,
);

void main() {
  test('mỗi tin có mã riêng', () {
    expect(newOutgoingId(), isNot(newOutgoingId()));
  });

  test('startOutgoing chặn bấm đúp cùng clientMessageId', () {
    final m = _msg('chào', id: 'm1');
    var state = const OutgoingDispatchState();
    state = startOutgoing(state, m);
    state = startOutgoing(state, m);

    expect(state.visibleFor('room-1'), hasLength(1));
    expect(state.inFlightIds, {'m1'});
    expect(state.isBlockedFromSubmit('m1'), isTrue);
  });

  test('accepted giữ widget ở trạng thái sent bên phía user (kể cả steer/followUp và chưa có ID room) tới khi có bước thật', () {
    for (final delivery in const ['', 'steer', 'followUp']) {
      final m = _msg('xin chào', id: 'id-$delivery', targetKey: 'draft-1');
      var state = startOutgoing(const OutgoingDispatchState(), m);
      expect(state.visibleFor('draft-1'), hasLength(1));

      state = settleOutgoingByResult(
        state,
        _res(
          m.id,
          status: ChatSendStatus.accepted,
          delivery: delivery,
          conversationId: '',
          rootId: '',
        ),
      );
      final kept = state.visibleFor('draft-1');
      expect(kept, hasLength(1));
      expect(kept.first.status, OutgoingStatus.sent);
      expect(kept.first.delivery, delivery);
      expect(state.unconfirmedById, isEmpty);
      expect(state.settledIds.contains(m.id), isTrue);
      expect(state.inFlightIds, isEmpty);

      state = settleOutgoingFromSocket(state, m.id);
      expect(state.visibleFor('draft-1'), isEmpty);
    }
  });

  test('Echo bàn giao PM cũ chỉ gỡ tin khớp cả nội dung và ảnh', () {
    const text = 'Xem ảnh\nvà kiểm tra lỗi';
    const prefix =
        '<muop-handoff-context version="1" mode="full">\r\n'
        'Cuộc hội thoại "Test" được bàn giao từ một model khác sang bạn để tiếp tục thực thi.\r\n'
        'Tin cũ\r\n</muop-handoff-context>\r\n\r\n';
    final old = _userStep(0, text);
    final message = _msg(
      text,
      images: [_img('test.png')],
    ).copyWith(afterStepKey: stepKey(old));
    final state = settleOutgoingByResult(
      startOutgoing(const OutgoingDispatchState(), message),
      _res(
        message.id,
        status: ChatSendStatus.accepted,
        conversationId: 'room-1',
      ),
    );
    AgentStep echo(String content, {int images = 1, bool pm = true}) =>
        AgentStep.fromJson({
          ..._userStep(1, content).toJson(),
          'pmMode': pm,
          'imageCount': images,
        });
    for (final other in [
      echo('$prefix$text', images: 0),
      echo('${prefix}Khác $text'),
      echo('$prefix$text', pm: false),
      echo('Trích dẫn $prefix$text'),
      echo('<muop-handoff-context version="1" mode="full">\nCuộc hội thoại "Test"\n$text'),
    ]) {
      final kept = reconcileUnlinkedOutgoing(state, 'room-1', [old, other]);
      expect(kept.visibleFor('room-1'), hasLength(1));
    }
    final step = echo('$prefix$text');
    expect(step.content, text);
    expect(step.imageCount, 1);
    final done = reconcileUnlinkedOutgoing(state, 'room-1', [old, step]);
    expect(done.visibleFor('room-1'), isEmpty);
  });

  test('Bước thiếu mã tin chỉ ghép mỗi bước mới với một tin đã gửi', () {
    final old = _userStep(0, 'Trùng');
    final first = _userStep(1, 'Trùng');
    final second = _userStep(2, 'Trùng');
    var state = const OutgoingDispatchState();
    for (final id in ['a', 'b']) {
      final m = _msg('Trùng', id: id).copyWith(afterStepKey: stepKey(old));
      state = startOutgoing(state, m);
      final ack = _res(
        id,
        status: ChatSendStatus.accepted,
        conversationId: 'room-1',
      );
      state = settleOutgoingByResult(state, ack);
      state = settleOutgoingByResult(state, ack);
    }
    state = reconcileUnlinkedOutgoing(state, 'other', [old, first]);
    state = reconcileUnlinkedOutgoing(state, 'room-1', [
      old,
      first.copyWith(clientMessageId: 'other-id'),
      second.copyWith(type: 'PLANNER_RESPONSE'),
    ]);
    expect(state.visibleFor('room-1'), hasLength(2));
    for (var i = 0; i < 2; i++) {
      state = reconcileUnlinkedOutgoing(state, 'room-1', [old, first]);
      expect(state.visibleFor('room-1').single.id, 'b');
    }
    state = reconcileUnlinkedOutgoing(state, 'room-1', [old, first, second]);
    expect(state.visibleFor('room-1'), isEmpty);
  });

  test('Bước thiếu mã tin: bước đã ghép cho tin 1 không làm mất tin 2 vẫn đang sending', () {
    final old = _userStep(0, 'Trùng');
    final first = _userStep(1, 'Trùng');
    final second = _userStep(2, 'Trùng');
    var state = const OutgoingDispatchState();
    final m1 = _msg('Trùng', id: 'a').copyWith(afterStepKey: stepKey(old));
    final m2 = _msg('Trùng', id: 'b').copyWith(afterStepKey: stepKey(old));
    state = startOutgoing(state, m1);
    state = startOutgoing(state, m2);
    state = settleOutgoingByResult(
      state,
      _res('a', status: ChatSendStatus.accepted, conversationId: 'room-1'),
    );

    // Bước first đến khi b vẫn đang sending: chỉ a được thay thế, first được đánh dấu đã dùng.
    state = reconcileUnlinkedOutgoing(state, 'room-1', [old, first]);
    expect(state.visibleFor('room-1').single.id, 'b');
    expect(state.visibleFor('room-1').single.status, OutgoingStatus.sending);

    // b nhận accepted và có đợt đồng bộ mới nhưng vẫn chỉ có [old, first]: b phải được giữ lại.
    state = settleOutgoingByResult(
      state,
      _res('b', status: ChatSendStatus.accepted, conversationId: 'room-1'),
    );
    state = reconcileUnlinkedOutgoing(state, 'room-1', [old, first]);
    expect(state.visibleFor('room-1').single.id, 'b');
    expect(state.visibleFor('room-1').single.status, OutgoingStatus.sent);

    // Khi bước second thực sự về: b mới được gỡ.
    state = reconcileUnlinkedOutgoing(state, 'room-1', [old, first, second]);
    expect(state.visibleFor('room-1'), isEmpty);
  });

  test('Kết thúc lượt chỉ dọn steer không có bước riêng, giữ tin xếp hàng', () {
    var state = const OutgoingDispatchState();
    for (final id in ['steer', 'followUp']) {
      state = startOutgoing(state, _msg(id, id: id));
      state = settleOutgoingByResult(
        state,
        _res(
          id,
          status: ChatSendStatus.accepted,
          conversationId: 'room-1',
          delivery: id,
        ),
      );
    }
    state = reconcileUnlinkedOutgoing(state, 'room-1', []);
    expect(state.visibleFor('room-1'), hasLength(2));
    state = reconcileUnlinkedOutgoing(state, 'room-1', [], turnEnded: true);
    expect(state.visibleFor('room-1').single.id, 'followUp');
  });

  test('accepted có roomId mới chuyển targetKey sang roomId để không mất tin khi mở room', () {
    final m = _msg(
      'tin đầu',
      id: 'm-first',
      targetKey: 'draft-1',
      draftId: 'draft-1',
    );
    var state = startOutgoing(const OutgoingDispatchState(), m);
    state = settleOutgoingByResult(
      state,
      _res(
        'm-first',
        status: ChatSendStatus.accepted,
        conversationId: 'room-created',
        rootId: 'room-created',
      ),
    );
    expect(state.visibleFor('draft-1'), isEmpty);
    expect(state.visibleFor('room-created'), hasLength(1));
    expect(state.visibleFor('room-created').first.status, OutgoingStatus.sent);

    state = settleOutgoingFromSocket(state, m.id);
    expect(state.visibleFor('room-created'), isEmpty);
  });

  test('failed giữ đúng nội dung và ảnh, retry dùng lại cùng ID, thành công chuyển sang sent rồi xóa khi có bước thật', () {
    final image = _img('a.png');
    final m = _msg('xem ảnh', id: 'm-fail', images: [image]);
    var state = startOutgoing(const OutgoingDispatchState(), m);

    state = settleOutgoingByResult(
      state,
      _res('m-fail', status: ChatSendStatus.failed, error: 'từ chối'),
    );
    final failedList = state.visibleFor('room-1');
    expect(failedList, hasLength(1));
    expect(failedList.first.status, OutgoingStatus.failed);
    expect(failedList.first.id, 'm-fail');
    expect(failedList.first.text, 'xem ảnh');
    expect(failedList.first.images, [image]);
    expect(failedList.first.error, 'từ chối');
    expect(state.unconfirmedById, isEmpty);
    expect(state.isBlockedFromSubmit('m-fail'), isFalse);

    state = retryOutgoing(state, 'm-fail');
    expect(state.visibleFor('room-1').first.status, OutgoingStatus.sending);
    expect(state.visibleFor('room-1').first.id, 'm-fail');
    expect(state.inFlightIds, {'m-fail'});

    state = settleOutgoingByResult(
      state,
      _res(
        'm-fail',
        status: ChatSendStatus.accepted,
        conversationId: 'c1',
        rootId: 'c1',
      ),
    );
    expect(state.visibleFor('c1'), hasLength(1));
    expect(state.visibleFor('c1').first.status, OutgoingStatus.sent);
    expect(state.settledIds, {'m-fail'});

    state = settleOutgoingFromSocket(state, m.id);
    expect(state.visibleFor('c1'), isEmpty);
  });

  test('pending và unknown tách khỏi danh sách chat sang unconfirmedById, không cho retry trực tiếp', () {
    final image = _img('b.png');
    final m = _msg('gửi ảnh', id: 'm-timeout', images: [image]);
    var state = startOutgoing(const OutgoingDispatchState(), m);

    state = settleOutgoingByResult(
      state,
      _res('m-timeout', status: ChatSendStatus.unknown, error: 'timeout'),
      now: DateTime(2026, 12, 23, 10, 1),
    );
    expect(state.visibleFor('room-1'), isEmpty);
    expect(state.hasPendingCheckFor('room-1'), isTrue);
    expect(state.unconfirmedById['m-timeout']?.status, ChatSendStatus.unknown);
    expect(
      state.unconfirmedById['m-timeout']?.statusLabel,
      contains('Chưa xác định được trạng thái gửi'),
    );

    // Không cho retry trực tiếp khi chưa xác nhận thất bại
    final afterRetryAttempt = retryOutgoing(state, 'm-timeout');
    expect(afterRetryAttempt.visibleFor('room-1'), isEmpty);
    expect(afterRetryAttempt.inFlightIds, isEmpty);

    // Chuyển sang pending khi đang kiểm tra lại
    state = settleOutgoingByResult(
      state,
      _res('m-timeout', status: ChatSendStatus.pending),
      now: DateTime(2026, 12, 23, 10, 2),
    );
    expect(state.visibleFor('room-1'), isEmpty);
    expect(
      state.unconfirmedById['m-timeout']?.statusLabel,
      'Đang kiểm tra trạng thái gửi…',
    );

    // Khi máy chủ xác nhận failed: khôi phục bong bóng lỗi kèm nội dung và ảnh
    state = settleOutgoingByResult(
      state,
      _res('m-timeout', status: ChatSendStatus.failed, error: 'chưa chạy'),
    );
    expect(state.unconfirmedById, isEmpty);
    final restored = state.visibleFor('room-1');
    expect(restored, hasLength(1));
    expect(restored.first.id, 'm-timeout');
    expect(restored.first.text, 'gửi ảnh');
    expect(restored.first.images, [image]);
    expect(restored.first.status, OutgoingStatus.failed);
  });

  test(
    'socket đến trước ACK: gỡ widget ngay và ACK trễ không dựng lại widget',
    () {
      final m = _msg('chào', id: 'm-early');
      var state = startOutgoing(const OutgoingDispatchState(), m);

      state = settleOutgoingFromSocket(state, 'm-early');
      expect(state.visibleFor('room-1'), isEmpty);
      expect(state.unconfirmedById, isEmpty);
      expect(state.inFlightIds, isEmpty);
      expect(state.settledIds, {'m-early'});

      // ACK trễ dù là failed, pending, unknown hay accepted đều không dựng lại widget
      for (final lateStatus in ChatSendStatus.values) {
        state = settleOutgoingByResult(
          state,
          _res('m-early', status: lateStatus, error: 'ACK trễ'),
        );
        expect(state.visibleFor('room-1'), isEmpty);
        expect(state.unconfirmedById, isEmpty);
      }

      // Không cho startOutgoing lại cùng ID đã chốt
      state = startOutgoing(state, m);
      expect(state.visibleFor('room-1'), isEmpty);
    },
  );

  test('hai tin cùng nội dung được xử lý hoàn toàn độc lập theo ID', () {
    final m1 = _msg('cùng nội dung', id: 'm-dup-1');
    final m2 = _msg('cùng nội dung', id: 'm-dup-2');
    var state = const OutgoingDispatchState();
    state = startOutgoing(state, m1);
    state = startOutgoing(state, m2);
    expect(state.visibleFor('room-1').map((e) => e.id), ['m-dup-1', 'm-dup-2']);

    // Tin 1 accepted: tin 1 chuyển sent (vẫn giữ), tin 2 vẫn sending
    state = settleOutgoingByResult(
      state,
      _res(
        'm-dup-1',
        status: ChatSendStatus.accepted,
        conversationId: 'room-1',
      ),
    );
    expect(state.visibleFor('room-1').map((e) => (e.id, e.status)), [
      ('m-dup-1', OutgoingStatus.sent),
      ('m-dup-2', OutgoingStatus.sending),
    ]);

    // Bước có mã m-dup-1 chỉ thay thế tin thứ nhất.
    state = settleOutgoingFromSocket(state, m1.id);
    expect(state.visibleFor('room-1').map((e) => e.id), ['m-dup-2']);

    // Tin 2 failed: chỉ tin 2 giữ để retry
    state = settleOutgoingByResult(
      state,
      _res('m-dup-2', status: ChatSendStatus.failed, error: 'lỗi tạm'),
    );
    expect(state.visibleFor('room-1').single.id, 'm-dup-2');
    expect(state.visibleFor('room-1').single.status, OutgoingStatus.failed);
  });

  test('cancelOutgoing chỉ huỷ tin failed; removeUnconfirmedOutgoing xóa bản ghi đối soát', () {
    final sending = _msg('a', id: 's1');
    final failed = _msg('b', id: 'f1');
    final unknown = _msg('c', id: 'u1');
    var state = const OutgoingDispatchState();
    state = startOutgoing(state, sending);
    state = startOutgoing(state, failed);
    state = startOutgoing(state, unknown);
    state = settleOutgoingByResult(
      state,
      _res('f1', status: ChatSendStatus.failed, error: 'err'),
    );
    state = settleOutgoingByResult(
      state,
      _res('u1', status: ChatSendStatus.unknown, error: 'timeout'),
    );

    state = cancelOutgoing(state, 's1');
    expect(state.findVisibleById('s1'), isNotNull);

    state = cancelOutgoing(state, 'f1');
    expect(state.findVisibleById('f1'), isNull);

    state = removeUnconfirmedOutgoing(state, 'u1');
    expect(state.unconfirmedById, isEmpty);
  });

  test('visibleOutgoing không so nội dung steps hay baselineCount, chỉ lọc sending/failed và settledIds', () {
    final now = DateTime(2026, 12, 23, 10, 1);
    final m1 = _msg('chào', id: 'm1', status: OutgoingStatus.sending);
    final m2 = _msg('chào', id: 'm2', status: OutgoingStatus.failed);
    // Dù steps đã có bước USER_INPUT trùng nội dung, vẫn không ẩn dựa vào nội dung
    expect(
      visibleOutgoing([m1, m2], [_userStep(0, 'chào')], now).map((m) => m.id),
      ['m1', 'm2'],
    );
    // Chỉ ẩn khi đúng ID đã nằm trong settledClientMessageIds
    expect(
      visibleOutgoing(
        [m1, m2],
        const [],
        now,
        settledClientMessageIds: {'m1'},
      ).map((m) => m.id),
      ['m2'],
    );
  });
}
