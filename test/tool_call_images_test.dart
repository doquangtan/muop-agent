import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

void main() {
  test('ToolCallInfo đọc imageUrls từ kết quả tool và ghi lại đủ', () {
    final call = ToolCallInfo.fromJson({
      'name': 'Read',
      'args': {'file_path': '/tmp/pk_limit.png'},
      'summaryLabel': 'Read',
      'targetPath': '/tmp/pk_limit.png',
      'repoTag': 'system',
      'imageUrls': ['/api/chat/attachment?cid=s&uuid=u&i=0'],
    });
    expect(call.imageUrls, ['/api/chat/attachment?cid=s&uuid=u&i=0']);
    expect(call.toJson()['imageUrls'], call.imageUrls);
  });

  test('ToolCallInfo không có imageUrls thì rỗng và không ghi khóa', () {
    final call = ToolCallInfo.fromJson({
      'name': 'Bash',
      'args': const {},
      'summaryLabel': 'Bash',
    });
    expect(call.imageUrls, isEmpty);
    expect(call.toJson().containsKey('imageUrls'), isFalse);
  });
}
