import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/agy_auth/data/agy_auth_repository_impl.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_auth_entities.dart';

/// Gateway giả: [emitEvent] đẩy payload như socket `agy:auth:update` từ server
class _FakeSocketTransport implements SocketTransport {
  final _events = <String, StreamController<dynamic>>{};

  StreamController<dynamic> _controller(String event) =>
      _events.putIfAbsent(
        event,
        () => StreamController<dynamic>.broadcast(),
      );

  void emitEvent(String event, dynamic data) => _controller(event).add(data);

  @override
  String get connectedBaseUrl => 'http://127.0.0.1:8787';

  @override
  bool get connected => true;

  @override
  Stream<bool> get statusStream => const Stream.empty();

  @override
  Stream<void> get connectEvents => const Stream.empty();

  @override
  Stream<dynamic> on(String event) => _controller(event).stream;

  @override
  void emit(String event, [dynamic data]) {}

  @override
  Future<dynamic> emitWithAck(String event, dynamic data) async =>
      <String, dynamic>{};

  Future<void> dispose() async {
    for (final controller in _events.values) {
      await controller.close();
    }
  }
}

Map<String, dynamic> _payload({
  bool loggedIn = true,
  String? accountId,
}) =>
    <String, dynamic>{
      'ok': true,
      'loggedIn': loggedIn,
      'error': '',
      'phase': loggedIn ? 'logged_in' : 'logged_out',
      'accountId': ?accountId,
    };

void main() {
  late _FakeSocketTransport gateway;
  late AgyAuthRepositoryImpl repository;
  late List<AgyAuthState> received;
  late StreamSubscription<AgyAuthState> subscription;

  setUp(() {
    gateway = _FakeSocketTransport();
    repository = AgyAuthRepositoryImpl(gateway);
    received = <AgyAuthState>[];
    subscription = repository.updates.listen(received.add);
  });

  tearDown(() async {
    await subscription.cancel();
    await gateway.dispose();
  });

  test('event không có accountId vẫn cập nhật trạng thái agy chính', () async {
    gateway.emitEvent('agy:auth:update', _payload(loggedIn: true));
    await pumpEventQueue();

    expect(received, hasLength(1));
    expect(received.single.loggedIn, isTrue);
    expect(received.single.phase, 'logged_in');
  });

  test('event có accountId khác rỗng (sandbox) bị bỏ qua', () async {
    gateway.emitEvent(
      'agy:auth:update',
      _payload(loggedIn: true, accountId: 'sb-x'),
    );
    await pumpEventQueue();

    expect(received, isEmpty);

    // Sau event sandbox, event của agy chính vẫn đến bình thường
    gateway.emitEvent('agy:auth:update', _payload(loggedIn: false));
    await pumpEventQueue();

    expect(received, hasLength(1));
    expect(received.single.loggedIn, isFalse);
  });

  test('accountId rỗng vẫn được xử lý như agy chính', () async {
    gateway.emitEvent(
      'agy:auth:update',
      _payload(loggedIn: true, accountId: ''),
    );
    await pumpEventQueue();

    expect(received, hasLength(1));
    expect(received.single.loggedIn, isTrue);
  });
}
