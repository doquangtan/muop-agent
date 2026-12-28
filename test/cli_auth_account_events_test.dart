import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/claude_auth/data/claude_auth_repository_impl.dart';
import 'package:muop_agent/features/claude_auth/domain/claude_auth_entities.dart';
import 'package:muop_agent/features/codex_auth/data/codex_auth_repository_impl.dart';
import 'package:muop_agent/features/codex_auth/domain/codex_auth_entities.dart';
import 'package:muop_agent/features/quota/data/quota_repository_impl.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';

class _Emitted {
  _Emitted(this.event, this.data);
  final String event;
  final dynamic data;
}

class _FakeSocket implements SocketTransport {
  final _events = <String, StreamController<dynamic>>{};
  final emitted = <_Emitted>[];
  dynamic ack = <String, dynamic>{};
  bool failAck = false;

  StreamController<dynamic> _c(String e) =>
      _events.putIfAbsent(e, () => StreamController<dynamic>.broadcast());

  void push(String event, dynamic data) => _c(event).add(data);

  @override
  String get connectedBaseUrl => 'http://127.0.0.1:8787';
  @override
  bool get connected => true;
  @override
  Stream<bool> get statusStream => const Stream.empty();
  @override
  Stream<void> get connectEvents => const Stream.empty();
  @override
  Stream<dynamic> on(String event) => _c(event).stream;
  @override
  void emit(String event, [dynamic data]) {}
  @override
  Future<dynamic> emitWithAck(String event, dynamic data) async {
    emitted.add(_Emitted(event, data));
    if (failAck) throw Exception('mất kết nối');
    return ack;
  }
}

Map<String, dynamic> _claude({
  String accountId = '',
  bool loggedIn = false,
  String email = '',
}) => {
  'ok': true,
  'loggedIn': loggedIn,
  'email': email,
  'subscriptionType': 'pro',
  'loginUrl': '',
  'error': '',
  'phase': loggedIn ? 'logged_in' : 'idle',
  'accountId': accountId,
};

Map<String, dynamic> _codex({
  String accountId = '',
  bool loggedIn = false,
  String email = '',
}) => {
  'ok': true,
  'loggedIn': loggedIn,
  'email': email,
  'planType': 'plus',
  'loginUrl': '',
  'error': '',
  'phase': loggedIn ? 'logged_in' : 'idle',
  'accountId': accountId,
};

void main() {
  group('ClaudeAuthState accountId', () {
    test('JSON cũ không có accountId → Main', () {
      final s = ClaudeAuthState.fromJson({'ok': true, 'loggedIn': true});
      expect(s.accountId, '');
      expect(s.isMain, isTrue);
    });

    test('accountId=main hoặc rỗng → Main; sb-... giữ nguyên', () {
      expect(ClaudeAuthState.fromJson({'accountId': 'main'}).isMain, isTrue);
      expect(ClaudeAuthState.fromJson({'accountId': '  '}).isMain, isTrue);
      expect(ClaudeAuthState.fromJson({'accountId': 'sb-1'}).accountId, 'sb-1');
    });
  });

  group('ClaudeAuthRepositoryImpl theo tài khoản', () {
    test('updates (Main) bỏ qua sự kiện sandbox', () async {
      final socket = _FakeSocket();
      final repo = ClaudeAuthRepositoryImpl(socket);
      final main = <ClaudeAuthState>[];
      final sub = repo.updates.listen(main.add);

      socket.push('claude:auth:update', _claude(email: 'main@x'));
      socket.push(
        'claude:auth:update',
        _claude(accountId: 'sb-1', loggedIn: true, email: 'sb@x'),
      );
      // Server cũ: không có accountId, bọc trong List như socket_io_client.
      socket.push('claude:auth:update', [
        {'ok': true, 'loggedIn': true, 'email': 'old@x'},
      ]);
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();

      expect(main.map((s) => s.email), ['main@x', 'old@x']);
    });

    test('updatesFor lọc đúng accountId; sandboxUpdates chỉ sandbox', () async {
      final socket = _FakeSocket();
      final repo = ClaudeAuthRepositoryImpl(socket);
      final one = <ClaudeAuthState>[];
      final all = <ClaudeAuthState>[];
      final s1 = repo.updatesFor('sb-1').listen(one.add);
      final s2 = repo.sandboxUpdates.listen(all.add);

      socket.push('claude:auth:update', _claude(accountId: 'sb-1', email: '1'));
      socket.push('claude:auth:update', _claude(accountId: 'sb-2', email: '2'));
      socket.push('claude:auth:update', _claude(email: 'main'));
      socket.push('claude:auth:update', 'không phải map');
      await Future<void>.delayed(Duration.zero);
      await s1.cancel();
      await s2.cancel();

      expect(one.map((s) => s.email), ['1']);
      expect(all.map((s) => s.email), ['1', '2']);
    });

    test('lệnh Main không gửi accountId; lệnh sandbox gửi kèm', () async {
      final socket = _FakeSocket()..ack = _claude(accountId: 'sb-1');
      final repo = ClaudeAuthRepositoryImpl(socket);

      await repo.fetchStatus();
      await repo.startLogin();
      await repo.fetchStatusFor('sb-1');
      await repo.startLoginFor('sb-1');
      await repo.submitCodeFor('sb-1', 'abc');
      await repo.submitCode('xyz');
      await repo.cancelLoginFor('sb-1');
      await repo.logoutFor('sb-1');

      final got = socket.emitted.map((e) => '${e.event} ${e.data}').toList();
      expect(got, [
        'claude:auth:status {}',
        'claude:auth:start {}',
        'claude:auth:status {accountId: sb-1}',
        'claude:auth:start {accountId: sb-1}',
        'claude:auth:submit {code: abc, accountId: sb-1}',
        'claude:auth:submit {code: xyz}',
        'claude:auth:cancel {accountId: sb-1}',
        'claude:auth:logout {accountId: sb-1}',
      ]);
    });

    test('ack lỗi/sai kiểu trả failure mang đúng accountId', () async {
      final socket = _FakeSocket()..failAck = true;
      final repo = ClaudeAuthRepositoryImpl(socket);
      final s = await repo.startLoginFor('sb-1');
      expect(s.ok, isFalse);
      expect(s.accountId, 'sb-1');
      expect(s.error, contains('Không gọi được server'));

      socket
        ..failAck = false
        ..ack = 'rác';
      final bad = await repo.fetchStatus();
      expect(bad.ok, isFalse);
      expect(bad.isMain, isTrue);
    });

    test('ack nhận List bọc ngoài và đọc được accountId', () async {
      final socket = _FakeSocket()
        ..ack = [_claude(accountId: 'sb-3', loggedIn: true, email: 'e@x')];
      final s = await ClaudeAuthRepositoryImpl(socket).fetchStatusFor('sb-3');
      expect(s.loggedIn, isTrue);
      expect(s.accountId, 'sb-3');
    });
  });

  group('CodexAuthRepositoryImpl theo tài khoản', () {
    test('CodexAuthState JSON cũ → Main', () {
      final s = CodexAuthState.fromJson({'ok': true});
      expect(s.isMain, isTrue);
      expect(CodexAuthState.fromJson({'accountId': 'sb-1'}).accountId, 'sb-1');
    });

    test('updates (Main) bỏ qua sandbox, updatesFor lọc đúng', () async {
      final socket = _FakeSocket();
      final repo = CodexAuthRepositoryImpl(socket);
      final main = <CodexAuthState>[];
      final one = <CodexAuthState>[];
      final s1 = repo.updates.listen(main.add);
      final s2 = repo.updatesFor('sb-1').listen(one.add);

      socket.push('codex:auth:update', _codex(email: 'main'));
      socket.push('codex:auth:update', _codex(accountId: 'sb-1', email: 'one'));
      socket.push('codex:auth:update', _codex(accountId: 'sb-2', email: 'two'));
      await Future<void>.delayed(Duration.zero);
      await s1.cancel();
      await s2.cancel();

      expect(main.map((s) => s.email), ['main']);
      expect(one.map((s) => s.email), ['one']);
    });

    test('lệnh socket gửi accountId đúng quy ước', () async {
      final socket = _FakeSocket()..ack = _codex(accountId: 'sb-1');
      final repo = CodexAuthRepositoryImpl(socket);
      await repo.fetchStatus();
      await repo.startLoginFor('sb-1');
      await repo.cancelLoginFor('sb-1');
      await repo.logoutFor('sb-1');
      await repo.logout();
      expect(socket.emitted.map((e) => '${e.event} ${e.data}').toList(), [
        'codex:auth:status {}',
        'codex:auth:start {accountId: sb-1}',
        'codex:auth:cancel {accountId: sb-1}',
        'codex:auth:logout {accountId: sb-1}',
        'codex:auth:logout {}',
      ]);
    });

    test('đường dẫn REST trạng thái', () {
      expect(
        CodexAuthRepositoryImpl.statusPathFor(''),
        '/api/codex/auth/status',
      );
      expect(
        CodexAuthRepositoryImpl.statusPathFor('main'),
        '/api/codex/auth/status',
      );
      expect(
        CodexAuthRepositoryImpl.statusPathFor('sb-1'),
        '/api/codex/auth/status?accountId=sb-1',
      );
    });

    test('ack lỗi trả failure mang accountId', () async {
      final socket = _FakeSocket()..failAck = true;
      final s = await CodexAuthRepositoryImpl(socket).logoutFor('sb-9');
      expect(s.ok, isFalse);
      expect(s.accountId, 'sb-9');
    });
  });

  group('QuotaRepositoryImpl.accountUpdates (quotas:update)', () {
    Map<String, dynamic> report(String provider) => {
      'provider': provider,
      'groups': <dynamic>[],
      'error': '',
    };

    test('chỉ phát payload có accountId; bản chụp Main bị bỏ', () async {
      final socket = _FakeSocket();
      final repo = QuotaRepositoryImpl(gateway: socket);
      final got = <QuotaAccountUpdate>[];
      final sub = repo.accountUpdates.listen(got.add);

      // Bản chụp Main (không accountId).
      socket.push('quotas:update', {
        'agy': report('agy'),
        'claude': report('claude'),
        'codex': report('codex'),
      });
      socket.push('quotas:update', {
        'accountId': 'sb-1',
        'provider': 'claude',
        'claude': report('claude'),
      });
      socket.push('quotas:update', [
        {'accountId': 'sb-2', 'provider': 'codex', 'codex': report('codex')},
      ]);
      // Thiếu báo cáo hoặc provider → bỏ.
      socket.push('quotas:update', {'accountId': 'sb-3', 'provider': 'codex'});
      socket.push('quotas:update', {'accountId': 'sb-4'});
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();

      expect(got.map((u) => '${u.accountId}/${u.provider}'), [
        'sb-1/claude',
        'sb-2/codex',
      ]);
      expect(got.first.report.provider, 'claude');
    });

    test('không có gateway thì luồng rỗng', () async {
      final repo = QuotaRepositoryImpl();
      expect(await repo.accountUpdates.isEmpty, isTrue);
    });
  });
}
