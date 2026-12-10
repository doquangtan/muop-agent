import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/processes/domain/process_entities.dart';
import 'package:muop_agent/features/processes/domain/process_repository.dart';
import 'package:muop_agent/features/processes/presentation/process_screen.dart';

/// Repository giả: chỉ trả một ảnh chụp cố định, không gửi tín hiệu nào
class _FakeRepo implements ProcessRepository {
  _FakeRepo(this.snapshot);

  final ProcessSnapshot snapshot;
  final StreamController<ProcessSnapshotResult> _watch =
      StreamController<ProcessSnapshotResult>.broadcast();

  @override
  Future<ProcessSnapshotResult> fetchSnapshot(String address, {required int hostId}) async =>
      ProcessSnapshotResult(ok: true, error: '', snapshot: snapshot);

  @override
  Stream<ProcessSnapshotResult> watchProcesses(int hostId) => _watch.stream;

  @override
  Future<ProcessKillResult> killProcess(
    String address, {
    required int hostId,
    required int pid,
    required String signal,
    String password = '',
  }) async =>
      ProcessKillResult.failure('không dùng trong test này');
}

Future<void> _pump(WidgetTester tester, ProcessSnapshot snap) async {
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
        repository: _FakeRepo(snap),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
}

void main() {
  testWidgets('mỗi nhân CPU hiện một thanh riêng với % của nhân đó', (tester) async {
    await _pump(
      tester,
      ProcessSnapshot(
        hostId: 8,
        hostName: 'Máy này',
        sampledAt: DateTime(2026, 12, 4, 10, 30),
        cpuCount: 3,
        memTotalKb: 16 * 1024 * 1024,
        cpuTotalPct: 60,
        cpuCores: const [
          CpuCore(index: 0, usagePct: 12.5),
          CpuCore(index: 1, usagePct: 95.0),
          CpuCore(index: 2, usagePct: 70.0),
        ],
        processes: const [],
      ),
    );

    expect(find.text('12.5%'), findsOneWidget);
    expect(find.text('95.0%'), findsOneWidget);
    expect(find.text('70.0%'), findsOneWidget);
    // Thứ tự nhân được giữ nguyên: nhân 0 đứng trước nhân 1
    expect(
      tester.getCenter(find.text('12.5%')).dx < tester.getCenter(find.text('95.0%')).dx ||
          tester.getCenter(find.text('12.5%')).dy < tester.getCenter(find.text('95.0%')).dy,
      isTrue,
    );
  });

  testWidgets('máy không có số liệu theo nhân (macOS) thì ghi rõ bằng chữ', (tester) async {
    await _pump(
      tester,
      ProcessSnapshot(
        hostId: 8,
        hostName: 'Mac',
        sampledAt: null,
        cpuCount: 8,
        memTotalKb: 16 * 1024 * 1024,
        processes: const [],
      ),
    );
    expect(find.text('Không có số liệu CPU theo nhân trên máy này'), findsOneWidget);
  });

  test('đọc cpuCores và cpuTotalPct từ JSON của server', () {
    final snap = ProcessSnapshot.fromJson({
      'hostId': 8,
      'hostName': 'Máy này',
      'cpuCount': 2,
      'memTotalKb': 1024,
      'cpuTotalPct': 42.5,
      'cpuCores': [
        {'index': 0, 'usagePct': 40.0},
        {'index': 1, 'usagePct': 45.0},
      ],
      'processes': [],
    });
    expect(snap.cpuTotalPct, 42.5);
    expect(snap.cpuCores.map((c) => c.index), [0, 1]);
    expect(snap.cpuCores[1].usagePct, 45.0);
  });
}
