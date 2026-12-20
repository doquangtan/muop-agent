import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/zalobot/data/zalobot_repository_impl.dart';

void main() {
  test('404 khi máy chủ chưa có API mới báo lỗi rõ, không coi là thành công', () {
    final state = zaloBotStateFromReply(404, const {});
    expect(state.ok, isFalse);
    expect(state.error, contains('HTTP 404'));
  });

  test('lỗi HTTP kèm state của máy chủ giữ nguyên thông báo lỗi', () {
    final state = zaloBotStateFromReply(502, const {
      'ok': false,
      'error': 'Zalo từ chối BOT_TOKEN: invalid token',
      'hasToken': true,
    });
    expect(state.ok, isFalse);
    expect(state.error, 'Zalo từ chối BOT_TOKEN: invalid token');
  });

  test('200 có bot thì đọc được thông tin bot', () {
    final state = zaloBotStateFromReply(200, const {
      'ok': true,
      'error': '',
      'bot': {'id': '2251', 'displayName': 'Bot MuopAgents', 'accountName': 'bot.tniOEcCL'},
    });
    expect(state.ok, isTrue);
    expect(state.bot?.label, 'Bot MuopAgents');
  });

  test('200 nhưng ok=false không có lý do bị coi là lỗi', () {
    final state = zaloBotStateFromReply(200, const {'ok': false, 'error': ''});
    expect(state.ok, isFalse);
    expect(state.error, isNotEmpty);
  });
}
