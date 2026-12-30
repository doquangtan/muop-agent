import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/network/server_action.dart';
import 'package:muop_agent/features/connection/domain/connection_entities.dart';
import 'package:muop_agent/features/connection/domain/connection_repository.dart';
import 'package:muop_agent/features/settings/presentation/server_restart_button.dart';

class _Connection implements ConnectionRepository {
  final events = StreamController<bool>.broadcast();
  int checks = 0;
  @override
  Stream<bool> get socketConnectionStream => events.stream;
  @override
  bool isSocketConnected = true;
  @override
  Future<RemotePingResult> pingRemoteServer(String address) async {
    checks++;
    return RemotePingResult(isOnline: isSocketConnected, latencyMs: 1);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _Connection connection;
  late Completer<ServerActionResult> reply;
  late List<String> calls;
  setUp(() {
    connection = _Connection();
    calls = [];
    addTearDown(connection.events.close);
  });
  Future<void> show(WidgetTester tester, {bool enabled = true}) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ServerRestartButton(
            address: 'server-a',
            displayName: 'Máy thử',
            enabled: enabled,
            connection: connection,
            restart: (address) {
              calls.add(address);
              return reply.future;
            },
          ),
        ),
      ),
    );
  }

  Future<void> start(WidgetTester tester) async {
    reply = Completer();
    await show(tester);
    await tester.tap(find.text('Khởi động lại máy chủ'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Máy thử'), findsOneWidget);
    final button = find.text('Khởi động lại');
    await tester.tap(button);
    await tester.tap(button);
    await tester.pump();
    expect(calls, ['server-a']);
    expect(find.text('Đang khởi động lại…'), findsOneWidget);
  }

  Future<void> checkReconciled(WidgetTester tester) async {
    // Chờ Future hủy đăng ký stream hoàn tất trước khi kiểm tra GET.
    await tester.pumpAndSettle();
    await tester.runAsync(() async => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    expect(connection.checks, 1);
  }

  testWidgets('Khóa khi không sẵn sàng, hủy không gửi lệnh', (tester) async {
    await show(tester, enabled: false);
    expect(
      tester.widget<OutlinedButton>(find.byType(OutlinedButton)).onPressed,
      isNull,
    );
    await show(tester);
    await tester.tap(find.text('Khởi động lại máy chủ'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hủy'));
    await tester.pumpAndSettle();
    expect(calls, isEmpty);
  });

  testWidgets('Chờ ngắt và kết nối lại rồi đối soát', (tester) async {
    await start(tester);
    reply.complete(const ServerActionResult(ok: true));
    connection.events.add(true);
    await tester.pump();
    expect(connection.checks, 0);
    connection.events.add(false);
    connection.events.add(true);
    await checkReconciled(tester);
    expect(find.text('Đã kết nối lại với máy chủ.'), findsOneWidget);
  });

  testWidgets('Lỗi POST vẫn đối soát và mở khóa', (tester) async {
    await start(tester);
    reply.complete(
      const ServerActionResult(ok: false, error: 'Không có quyền'),
    );
    await checkReconciled(tester);
    expect(find.text('Không có quyền'), findsOneWidget);
    expect(find.text('Khởi động lại máy chủ'), findsOneWidget);
  });

  testWidgets('Hết giờ không báo thành công khi chưa thấy kết nối lại', (
    tester,
  ) async {
    await start(tester);
    reply.complete(const ServerActionResult(ok: true));
    await tester.pump();
    await tester.pump(const Duration(seconds: 31));
    await checkReconciled(tester);
    expect(find.textContaining('Chưa xác nhận'), findsOneWidget);
    expect(find.text('Khởi động lại máy chủ'), findsOneWidget);
  });
}
