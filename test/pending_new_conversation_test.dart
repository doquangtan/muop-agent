import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/domain/pending_new_conversation.dart';

void main() {
  final createdAt = DateTime(2026, 12, 23, 10, 0);

  PendingNewConversation makePending({
    String draftId = 'draft-1',
    String clientMessageId = 'cm-1',
    ChatSendStatus status = ChatSendStatus.pending,
    String conversationId = '',
    String rootId = '',
    String error = '',
  }) {
    return PendingNewConversation(
      draftId: draftId,
      clientMessageId: clientMessageId,
      createdAt: createdAt,
      serverAddress: 'http://127.0.0.1:8787',
      projectPath: '/workspace/app',
      model: 'agy:default',
      agentName: 'Coordinator',
      status: status,
      conversationId: conversationId,
      rootId: rootId,
      error: error,
    );
  }

  test('newDraftId sinh mã riêng cho mỗi lần mở chat mới', () {
    expect(newDraftId(), isNot(newDraftId()));
    expect(newDraftId(), startsWith('draft-'));
  });

  test('chỉ khớp đúng clientMessageId, không khớp mã rỗng hoặc khác mã', () {
    final pending = makePending(clientMessageId: 'cm-abc');
    expect(pending.matchesClientMessageId('cm-abc'), isTrue);
    expect(pending.matchesClientMessageId(' cm-abc '), isTrue);
    expect(pending.matchesClientMessageId('cm-xyz'), isFalse);
    expect(pending.matchesClientMessageId(''), isFalse);
  });

  test('applyResult bỏ qua phản hồi của clientMessageId khác', () {
    final pending = makePending(clientMessageId: 'cm-1');
    final next = pending.applyResult(
      const ChatSendResult(
        ok: true,
        status: ChatSendStatus.accepted,
        clientMessageId: 'cm-2',
        conversationId: 'wrong-room',
        rootId: 'wrong-room',
        projectPath: '/workspace/app',
      ),
    );
    expect(next.effectiveRoomId, isEmpty);
    expect(next.status, ChatSendStatus.pending);
  });

  test(
    'accepted chưa có ID room vẫn báo chờ xác nhận tin đầu và cần tra cứu',
    () {
      final pending = makePending(
        status: ChatSendStatus.accepted,
        conversationId: '',
        rootId: '',
      );
      expect(pending.isWaitingForRoomId, isTrue);
      expect(pending.needsStatusLookup, isTrue);
      expect(pending.statusLabel, 'Đang xác nhận tin đầu…');
    },
  );

  test(
    'accepted có rootId ưu tiên rootId và không bị hạ cấp bởi phản hồi trễ',
    () {
      final pending = makePending(clientMessageId: 'cm-1');
      final resolved = resolvePendingNewConversation(
        pending: pending,
        result: const ChatSendResult(
          ok: true,
          status: ChatSendStatus.accepted,
          clientMessageId: 'cm-1',
          conversationId: 'conv-child',
          rootId: 'root-main',
          projectPath: '/workspace/app',
          source: 'claude-cli',
        ),
      )!;
      expect(resolved.effectiveRoomId, 'root-main');
      expect(resolved.hasRoomId, isTrue);
      expect(resolved.needsStatusLookup, isFalse);
      expect(resolved.statusLabel, isEmpty);

      final afterLate = resolved.applyResult(
        const ChatSendResult(
          ok: false,
          status: ChatSendStatus.unknown,
          clientMessageId: 'cm-1',
          conversationId: '',
          projectPath: '/workspace/app',
          error: 'late timeout',
        ),
      );
      expect(afterLate.status, ChatSendStatus.accepted);
      expect(afterLate.effectiveRoomId, 'root-main');
    },
  );

  test('pending và unknown đều cần tra cứu và có nhãn tiếng Việt rõ ràng', () {
    final pending = makePending(status: ChatSendStatus.pending);
    expect(pending.needsStatusLookup, isTrue);
    expect(pending.statusLabel, 'Đang kiểm tra trạng thái gửi…');

    final unknown = makePending(
      status: ChatSendStatus.unknown,
      error: 'mất mạng',
    );
    expect(unknown.needsStatusLookup, isTrue);
    expect(unknown.statusLabel, 'Chưa xác định được trạng thái gửi: mất mạng');
  });

  test(
    'toJson và fromJson giữ nguyên thông tin đối soát sau khi khởi động lại',
    () {
      final original = makePending(
        draftId: 'draft-42',
        clientMessageId: 'cm-42',
        status: ChatSendStatus.unknown,
        conversationId: 'c42',
        rootId: 'r42',
        error: 'timeout',
      );
      final decoded = PendingNewConversation.fromJson(original.toJson());
      expect(decoded.draftId, 'draft-42');
      expect(decoded.clientMessageId, 'cm-42');
      expect(decoded.serverAddress, 'http://127.0.0.1:8787');
      expect(decoded.status, ChatSendStatus.unknown);
      expect(decoded.effectiveRoomId, 'r42');
      expect(decoded.error, 'timeout');
      expect(decoded.createdAt, createdAt);
    },
  );

  test('resolvePendingNewConversation trả null khi pending null', () {
    expect(
      resolvePendingNewConversation(
        pending: null,
        result: const ChatSendResult(
          ok: true,
          status: ChatSendStatus.accepted,
          clientMessageId: 'cm-1',
          conversationId: 'c1',
          projectPath: '/p',
        ),
      ),
      isNull,
    );
  });
}
