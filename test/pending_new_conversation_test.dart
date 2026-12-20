import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/chat/domain/pending_new_conversation.dart';

void main() {
  const pending = PendingNewConversation(
    prompt: 'Dùng các skill ui ux để sửa lại màn hình',
    baselineIds: {'old-running'},
  );

  bool match({
    String id = 'new-id',
    String prompt = 'Dùng các skill ui ux để sửa lại màn hình',
    bool running = true,
    PendingNewConversation p = pending,
  }) {
    return matchesPendingNewConversation(
      pending: p,
      conversationId: id,
      streamPrompt: prompt,
      isRunning: running,
    );
  }

  test('stream của đúng prompt vừa gửi được nhận', () {
    expect(match(), isTrue);
  });

  test('stream của conversation khác đang chạy không được nhận', () {
    expect(match(prompt: 'Tìm hiểu các chuẩn giao diện'), isFalse);
  });

  test('conversation đã đang chạy lúc gửi không được nhận', () {
    expect(match(id: 'old-running'), isFalse);
  });

  test('stream đã dừng hoặc chưa có id không được nhận', () {
    expect(match(running: false), isFalse);
    expect(match(id: ''), isFalse);
  });

  test('máy chủ thêm ngữ cảnh vào prompt vẫn khớp', () {
    expect(
      match(prompt: '[Thư mục làm việc] /x\n\nDùng các skill ui ux để sửa lại màn hình'),
      isTrue,
    );
  });

  test('chỉ gửi ảnh: dựa vào baseline', () {
    const imagesOnly = PendingNewConversation(
      prompt: '',
      baselineIds: {'old-running'},
    );
    expect(match(prompt: 'Hãy mô tả các ảnh đính kèm.', p: imagesOnly), isTrue);
    expect(match(id: 'old-running', p: imagesOnly), isFalse);
  });
}
