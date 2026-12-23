import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/processes/domain/process_entities.dart';
import 'package:muop_agent/features/processes/domain/process_repository.dart';
import 'package:muop_agent/features/processes/presentation/process_screen.dart';

ProcessRow _row(int pid, String cmd, double cpu, int rssKb, {String user = 'john'}) {
  return ProcessRow(
    pid: pid,
    ppid: 1,
    user: user,
    state: 'S',
    cpuPct: cpu,
    rssKb: rssKb,
    memPct: 1.5,
    elapsedSecs: 3600,
    command: cmd,
  );
}

ProcessSnapshot _snap(List<ProcessRow> rows) {
  return ProcessSnapshot(
    hostId: 8,
    hostName: 'Máy này',
    sampledAt: DateTime(2026, 12, 4, 10, 30, 5),
    cpuCount: 4,
    memTotalKb: 16 * 1024 * 1024,
    processes: rows,
  );
}

/// Repository giả: trả danh sách cố định, ghi lại các lần gửi tín hiệu và cho phép đẩy cập nhật realtime
class FakeProcessRepository implements ProcessRepository {
  FakeProcessRepository(this.snapshot);

  ProcessSnapshot snapshot;
  final StreamController<ProcessSnapshotResult> watchController =
      StreamController<ProcessSnapshotResult>.broadcast();
  final List<({int pid, String signal, String password})> kills = [];
  /// Kết quả của từng lần gửi tín hiệu theo thứ tự (lần cuối lặp lại)
  final List<Future<ProcessKillResult> Function()> killResults = [];
  int fetches = 0;

  @override
  Future<ProcessSnapshotResult> fetchSnapshot(String address, {required int hostId}) async {
    fetches++;
    return ProcessSnapshotResult(ok: true, error: '', snapshot: snapshot);
  }

  @override
  Stream<ProcessSnapshotResult> watchProcesses(int hostId) => watchController.stream;

  @override
  Future<ProcessKillResult> killProcess(
    String address, {
    required int hostId,
    required int pid,
    required String signal,
    String password = '',
  }) {
    kills.add((pid: pid, signal: signal, password: password));
    final index = kills.length - 1;
    if (killResults.isEmpty) {
      return Future.value(const ProcessKillResult(ok: true, error: ''));
    }
    return killResults[index < killResults.length ? index : killResults.length - 1]();
  }
}

Future<void> _pumpScreen(WidgetTester tester, FakeProcessRepository repo) async {
  tester.view.physicalSize = const Size(1200, 1000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF4C8DFF),
        brightness: Brightness.dark,
      ),
      home: ProcessScreenView(
        serverAddress: 'http://127.0.0.1:8787',
        hostId: 8,
        hostName: 'Máy này',
        repository: repo,
      ),
    ),
  );
  // Không dùng pumpAndSettle: spinner đang quay sẽ không bao giờ dừng
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
}

/// Mở menu tác vụ của tiến trình đầu tiên và chọn tín hiệu. Chờ hoạt ảnh mở menu và hộp thoại xong.
Future<void> _chooseSignal(WidgetTester tester, String menuItem) async {
  await tester.tap(find.byType(PopupMenuButton<String>).first);
  await tester.pumpAndSettle();
  await tester.tap(find.text(menuItem));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('sắp xếp CPU giảm dần và hiện đủ CPU/RAM từng tiến trình', (tester) async {
    final repo = FakeProcessRepository(_snap([
      _row(10, '/usr/bin/idle-app', 2.0, 100 * 1024),
      _row(11, '/usr/bin/busy-app --flag', 75.5, 300 * 1024),
    ]));
    await _pumpScreen(tester, repo);

    final busyY = tester.getCenter(find.text('busy-app')).dy;
    final idleY = tester.getCenter(find.text('idle-app')).dy;
    expect(busyY, lessThan(idleY), reason: 'CPU cao đứng trước');
    expect(find.text('CPU 75.5%'), findsOneWidget);
    expect(find.text('RAM 300 MB'), findsOneWidget);
    expect(find.textContaining('PID 11 · john · đang chờ'), findsOneWidget);
  });

  testWidgets('tìm kiếm lọc theo tên, lệnh, user hoặc PID', (tester) async {
    final repo = FakeProcessRepository(_snap([
      _row(10, '/usr/bin/node server.js', 5, 1024),
      _row(11, '/usr/bin/redis-server', 1, 2048, user: 'redis'),
    ]));
    await _pumpScreen(tester, repo);

    await tester.enterText(find.byType(TextField), 'redis');
    await tester.pump();
    expect(find.text('redis-server'), findsOneWidget);
    expect(find.text('node'), findsNothing);

    await tester.enterText(find.byType(TextField), 'khong-co');
    await tester.pump();
    expect(find.textContaining('Không có tiến trình khớp'), findsOneWidget);
  });

  testWidgets('cập nhật realtime qua socket thay danh sách cũ', (tester) async {
    final repo = FakeProcessRepository(_snap([_row(10, '/usr/bin/old-app', 1, 1024)]));
    await _pumpScreen(tester, repo);
    expect(find.text('old-app'), findsOneWidget);

    repo.watchController.add(ProcessSnapshotResult(
      ok: true,
      error: '',
      snapshot: _snap([_row(20, '/usr/bin/new-app', 9, 4096)]),
    ));
    await tester.pump();
    expect(find.text('new-app'), findsOneWidget);
    expect(find.text('old-app'), findsNothing);
  });

  testWidgets('kết thúc tiến trình: xác nhận, hiện đang dừng, rồi đối soát danh sách', (tester) async {
    final repo = FakeProcessRepository(_snap([_row(10, '/usr/bin/worker', 3, 2048)]));
    final gate = Completer<ProcessKillResult>();
    repo.killResults.add(() => gate.future);
    await _pumpScreen(tester, repo);
    final fetchesBefore = repo.fetches;

    await _chooseSignal(tester, 'Kết thúc (TERM)');
    expect(find.text('Kết thúc tiến trình?'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, 'Kết thúc'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    // Trạng thái bận hiện ngay trước khi server trả lời
    expect(find.text('Đang dừng…'), findsOneWidget);
    expect(repo.kills.single.signal, 'TERM');

    gate.complete(const ProcessKillResult(ok: true, error: ''));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Đang dừng…'), findsNothing);
    expect(repo.fetches, greaterThan(fetchesBefore), reason: 'đối soát sau thao tác');
    expect(find.text('Đã kết thúc worker (PID 10)'), findsOneWidget);
  });

  testWidgets('cần mật khẩu sudo thì hỏi lại và gửi kèm mật khẩu vừa nhập', (tester) async {
    final repo = FakeProcessRepository(_snap([_row(10, '/usr/sbin/root-daemon', 3, 2048, user: 'root')]));
    repo.killResults.add(() async => const ProcessKillResult(
          ok: false,
          error: '',
          needsPassword: true,
          passwordKind: 'sudo',
        ));
    repo.killResults.add(() async => const ProcessKillResult(ok: true, error: ''));
    await _pumpScreen(tester, repo);

    await _chooseSignal(tester, 'Buộc dừng (KILL)');
    await tester.tap(find.widgetWithText(FilledButton, 'Buộc dừng'));
    await tester.pumpAndSettle();

    expect(find.text('Nhập mật khẩu sudo'), findsOneWidget);
    await tester.enterText(
      find.descendant(of: find.byType(AlertDialog), matching: find.byType(TextField)),
      'bi-mat',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Xác nhận'));
    await tester.pumpAndSettle();

    expect(repo.kills.length, 2);
    expect(repo.kills.first.password, '');
    expect(repo.kills.last.password, 'bi-mat');
    expect(repo.kills.last.signal, 'KILL');
  });

  testWidgets('lỗi thì báo rõ bằng chữ và bỏ trạng thái bận', (tester) async {
    final repo = FakeProcessRepository(_snap([_row(10, '/usr/bin/stuck', 3, 2048)]));
    repo.killResults.add(() async => ProcessKillResult.failure('Không dừng được tiến trình'));
    await _pumpScreen(tester, repo);

    await _chooseSignal(tester, 'Kết thúc (TERM)');
    await tester.tap(find.widgetWithText(FilledButton, 'Kết thúc'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('Không dừng được tiến trình'), findsOneWidget);
    expect(find.text('Đang dừng…'), findsNothing);
    expect(find.byType(PopupMenuButton<String>), findsOneWidget, reason: 'nút được mở lại');
  });
}
