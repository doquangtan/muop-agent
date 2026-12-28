import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/accounts_common/data/cli_sandbox_repository.dart';
import 'package:muop_agent/features/accounts_common/domain/cli_sandbox_entities.dart';
import 'package:muop_agent/features/claude_auth/data/claude_auth_repository_impl.dart';
import 'package:muop_agent/features/claude_auth/presentation/claude_auth_section.dart';
import 'package:muop_agent/features/codex_auth/data/codex_auth_repository_impl.dart';
import 'package:muop_agent/features/codex_auth/domain/codex_auth_entities.dart';
import 'package:muop_agent/features/codex_auth/presentation/codex_auth_section.dart';
import 'package:muop_agent/features/quota/data/quota_repository_impl.dart';

const _id = 'sb-123456789abc';
const _url = 'https://example.org/login';
const _address = 'test.invalid';

class _Codex extends CodexAuthRepositoryImpl {
  _Codex(this.server) : super(server);
  final _Server server;

  @override
  Future<CodexAuthState?> fetchStatusRestFor(
    String address,
    String accountId,
  ) async => CodexAuthState.fromJson(server.status(accountId));
}

// Giả lập lớp vận chuyển, dùng repository thật của F1 cho cả hai provider.
class _Server implements SocketTransport {
  _Server(this.provider);
  final CliSandboxProvider provider;
  bool get claude => provider == CliSandboxProvider.claude;
  final events = StreamController<dynamic>.broadcast();
  final rows = <String, Map<String, dynamic>>{};
  final phases = <String, String>{};
  final requests = <String>[];
  final quotas = <String>[];
  String? code;
  bool supported = true;
  bool lockPort = false;
  bool listFailure = false;
  bool writeFailure = false;
  Completer<void>? writeGate;
  Completer<void>? loginGate;

  void add([String id = _id, String label = 'Công việc']) {
    rows[id] = {'id': id, 'label': label};
  }

  Map<String, dynamic> status(String id) {
    final phase = phases[id] ?? 'logged_out';
    final loggedIn = phase == 'logged_in';
    return {
      'ok': true,
      'accountId': id,
      'loggedIn': loggedIn,
      'phase': phase,
      if (phase.startsWith('waiting') || phase == 'verifying') 'loginUrl': _url,
      if (loggedIn) 'email': '$id@example.org',
      if (loggedIn) (claude ? 'subscriptionType' : 'planType'): 'pro',
    };
  }

  void login(String id) {
    phases[id] = 'logged_in';
    events.add(status(id));
  }

  Future<(int, Map<String, dynamic>)> rest(
    String address,
    String method,
    String path, {
    Map<String, dynamic>? body,
    Duration timeout = Duration.zero,
  }) async {
    requests.add(method);
    if (path == provider.sandboxPath) return (200, {'supported': supported});
    if (method == 'GET') {
      if (listFailure) return (503, {'error': 'Không tải được danh sách'});
      return (200, {'items': rows.values.toList()});
    }
    await writeGate?.future;
    if (writeFailure) {
      return (409, {'error': 'Tài khoản đang có lượt chat chạy'});
    }
    if (method == 'POST') add(_id, body!['label'] as String);
    if (method == 'PATCH') rows[path.split('/').last]!.addAll(body!);
    if (method == 'DELETE') rows.remove(path.split('/').last);
    return (200, rows[_id] ?? {'ok': true});
  }

  @override
  Future<dynamic> emitWithAck(String event, dynamic data) async {
    final id = data['accountId'] as String? ?? '';
    if (id.isEmpty) return status(id);
    final action = event.split(':').last;
    if (action == 'start') {
      await loginGate?.future;
      if (lockPort) {
        return {'ok': false, 'accountId': id, 'error': 'Cổng 1455 đang bận'};
      }
      phases[id] = claude ? 'waiting_code' : 'waiting_login';
    } else if (action == 'submit') {
      code = data['code'] as String;
      phases[id] = 'verifying';
    } else if (action == 'logout' || action == 'cancel') {
      phases[id] = 'logged_out';
    }
    return status(id);
  }

  @override
  Stream<dynamic> on(String event) =>
      event.endsWith(':auth:update') ? events.stream : const Stream.empty();
  @override
  void emit(String event, [dynamic data]) {}
  @override
  Stream<void> get connectEvents => const Stream.empty();
  @override
  Stream<bool> get statusStream => const Stream.empty();
  @override
  bool get connected => true;
  @override
  String get connectedBaseUrl => _address;
}

Future<void> _mount(
  WidgetTester tester,
  _Server server, {
  double width = 380,
  bool reduced = false,
}) async {
  final repo = CliSandboxRepositoryImpl(server.provider, request: server.rest);
  final quota = QuotaRepositoryImpl(
    getJson: (address, path, {Duration timeout = Duration.zero}) async {
      server.quotas.add(path);
      return {'groups': []};
    },
  );
  final section = server.claude
      ? ClaudeAuthSection(
          serverAddress: _address,
          repository: ClaudeAuthRepositoryImpl(server),
          sandboxRepository: repo,
          quotaRepository: quota,
        )
      : CodexAuthSection(
          serverAddress: _address,
          repository: _Codex(server),
          sandboxRepository: repo,
          quotaRepository: quota,
        );
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: Colors.blue,
        brightness: server.claude ? Brightness.dark : Brightness.light,
      ),
      home: MediaQuery(
        data: MediaQueryData(disableAnimations: reduced),
        child: Scaffold(
          body: SingleChildScrollView(
            child: SizedBox(width: width, child: section),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tap(
  WidgetTester tester,
  Finder target, {
  bool settle = true,
}) async {
  await tester.ensureVisible(target);
  await tester.tap(target);
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
  }
}

void main() {
  for (final provider in CliSandboxProvider.values) {
    late _Server server;
    setUp(() {
      server = _Server(provider);
      addTearDown(server.events.close);
    });

    testWidgets('$provider ẩn nếu máy chủ không hỗ trợ', (tester) async {
      server.supported = false;
      await _mount(tester, server);
      expect(find.text('Tài khoản sandbox'), findsNothing);
      expect(server.requests, ['GET']);
    });

    testWidgets(
      '$provider thêm, đổi tên, chia sẻ Git/SSH, xác nhận xóa và GET sau mỗi thay đổi',
      (tester) async {
        await _mount(tester, server);
        expect(find.text('Chưa có tài khoản sandbox nào.'), findsOneWidget);
        await _tap(tester, find.text('Thêm tài khoản sandbox'));
        await _tap(tester, find.text('Tạo'));
        expect(find.text('Tên tài khoản không được để trống'), findsOneWidget);
        await tester.enterText(find.byType(TextField), 'Công việc');
        server.writeGate = Completer();
        await _tap(tester, find.text('Tạo'), settle: false);
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('Đang tạo…'), findsOneWidget);
        expect(find.text('Chưa có tài khoản sandbox nào.'), findsOneWidget);
        server.writeGate!.complete();
        await tester.pumpAndSettle();
        expect(find.text('Công việc'), findsOneWidget);
        await _tap(tester, find.text('Đổi tên'));
        await tester.enterText(find.byType(TextField), 'Phụ');
        await _tap(tester, find.text('Lưu'));
        expect(find.text('Phụ'), findsOneWidget);
        for (final name in ['Git', 'SSH']) {
          final toggle = find.byKey(
            Key('${provider.name}-sandbox-share-${name.toLowerCase()}-$_id'),
          );
          server.writeGate = Completer();
          await _tap(tester, toggle, settle: false);
          expect(find.text('Đang bật chia sẻ $name…'), findsOneWidget);
          expect(tester.widget<Switch>(toggle).value, isFalse);
          expect(tester.widget<Switch>(toggle).onChanged, isNull);
          server.writeGate!.complete();
          await tester.pumpAndSettle();
          expect(tester.widget<Switch>(toggle).value, isTrue);
        }
        await _tap(tester, find.text('Xóa'));
        await _tap(tester, find.text('Hủy'));
        expect(server.requests, isNot(contains('DELETE')));
        await _tap(tester, find.text('Xóa'));
        await _tap(tester, find.text('Xóa tài khoản'));
        expect(find.text('Chưa có tài khoản sandbox nào.'), findsOneWidget);
        expect(server.requests, [
          'GET',
          'GET',
          'POST',
          'GET',
          'PATCH',
          'GET',
          'PATCH',
          'GET',
          'PATCH',
          'GET',
          'DELETE',
          'GET',
        ]);
      },
    );

    testWidgets(
      '$provider đăng nhập, xác thực, quota và đăng xuất đúng tài khoản',
      (tester) async {
        server.add();
        await _mount(tester, server, width: 260, reduced: true);
        server.loginGate = Completer();
        await _tap(tester, find.text('Đăng nhập'), settle: false);
        expect(find.text('Đang tạo link đăng nhập…'), findsOneWidget);
        expect(
          tester.widget<Switch>(find.byType(Switch).first).onChanged,
          isNull,
        );
        expect(find.text(_url), findsNothing);
        server.loginGate!.complete();
        await tester.pumpAndSettle();
        expect(find.text(_url), findsOneWidget);
        expect(server.requests.last, 'GET');
        if (server.claude) {
          await _tap(tester, find.text('Gửi mã'));
          expect(find.textContaining('Hãy dán mã'), findsOneWidget);
          await tester.enterText(find.byType(TextField), ' 1234 ');
          await _tap(tester, find.text('Gửi mã'));
          expect(server.code, '1234');
          expect(find.text('Đang xác thực…'), findsOneWidget);
        } else {
          expect(find.byType(TextField), findsNothing);
          expect(
            find.textContaining('Đang chờ đăng nhập trên trình duyệt'),
            findsOneWidget,
          );
        }
        server.login('sb-khac');
        await tester.pumpAndSettle();
        expect(find.text(_url), findsOneWidget);
        server.login(_id);
        await tester.pumpAndSettle();
        expect(find.text('$_id@example.org'), findsOneWidget);
        expect(find.text('PRO'), findsOneWidget);
        expect(find.text('Quota tài khoản'), findsOneWidget);
        expect(
          server.quotas.single,
          contains('/api/quota/${provider.apiSegment}?accountId=$_id'),
        );
        await _tap(tester, find.text('Đăng xuất'));
        await _tap(tester, find.widgetWithText(FilledButton, 'Đăng xuất'));
        expect(find.text('Đăng nhập'), findsOneWidget);
        expect(find.text('Quota tài khoản'), findsNothing);
        expect(server.phases[_id], 'logged_out');
      },
    );

    testWidgets('$provider khôi phục phiên chờ, hủy và cô lập các tài khoản', (
      tester,
    ) async {
      server.add();
      server.add('sb-2', 'Khác');
      server.phases[_id] = server.claude ? 'waiting_code' : 'waiting_login';
      server.phases['sb-2'] = 'logged_in';
      await _mount(tester, server);
      expect(find.text(_url), findsOneWidget);
      expect(find.text('sb-2@example.org'), findsOneWidget);
      await _tap(tester, find.text('Hủy đăng nhập'));
      expect(find.text(_url), findsNothing);
      expect(find.text('sb-2@example.org'), findsOneWidget);
      expect(server.phases[_id], 'logged_out');
    });

    testWidgets(
      '$provider lỗi tải, thử lại, lỗi PATCH và hết giờ vẫn mở khóa',
      (tester) async {
        server.add();
        server.listFailure = true;
        await _mount(tester, server);
        expect(find.text('Không tải được danh sách'), findsOneWidget);
        server.listFailure = false;
        await _tap(tester, find.text('Thử lại'));
        server.writeFailure = true;
        final toggle = find.byType(Switch).first;
        await _tap(tester, toggle);
        expect(find.text('Tài khoản đang có lượt chat chạy'), findsOneWidget);
        expect(tester.widget<Switch>(toggle).value, isFalse);
        server.writeGate = Completer();
        await _tap(tester, toggle, settle: false);
        await tester.pump(const Duration(seconds: 31));
        await tester.pumpAndSettle();
        expect(find.textContaining('phản hồi quá lâu'), findsOneWidget);
        expect(tester.widget<Switch>(toggle).onChanged, isNotNull);
        expect(server.requests.sublist(server.requests.length - 2), [
          'PATCH',
          'GET',
        ]);
        server.writeGate!.complete();
      },
    );

    if (provider == CliSandboxProvider.claude) {
      testWidgets(
        'Claude mất sự kiện xác thực vẫn đối soát và mở khóa khi hết giờ',
        (tester) async {
          server.add();
          server.phases[_id] = 'verifying';
          await _mount(tester, server, reduced: true);
          expect(find.text('Đang xác thực…'), findsOneWidget);
          await tester.pump(const Duration(seconds: 101));
          await tester.pumpAndSettle();
          expect(find.text('Đang xác thực…'), findsNothing);
          expect(find.textContaining('Xác thực quá lâu'), findsOneWidget);
          expect(
            tester.widget<Switch>(find.byType(Switch).first).onChanged,
            isNotNull,
          );
          expect(server.requests, ['GET', 'GET', 'GET']);
        },
      );
    }

    if (provider == CliSandboxProvider.codex) {
      testWidgets('Codex báo phiên đăng nhập khác đang giữ cổng 1455', (
        tester,
      ) async {
        server.add();
        server.lockPort = true;
        await _mount(tester, server);
        await _tap(tester, find.text('Đăng nhập'));
        expect(
          find.textContaining('Đang có phiên đăng nhập khác'),
          findsOneWidget,
        );
        expect(find.text(_url), findsNothing);
        server.lockPort = false;
        await _tap(tester, find.text('Đăng nhập'));
        expect(find.text(_url), findsOneWidget);
      });
    }
  }
}
