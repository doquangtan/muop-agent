import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/pm_plan_map_screen.dart';

/// Tiến trình live của task PM (`delegation:stream`) hiện trong sheet chi tiết task:
/// chỉ khi task đang chạy, cập nhật theo sự kiện, bỏ qua kế hoạch khác, ẩn khi lượt con xong.
class _FakeRepo extends DelegationRepository {
  _FakeRepo(this._plan);

  final PmPlan _plan;

  @override
  Future<PmPlan?> fetchLatestPlan(
    String address, {
    String? parentConversationId,
    String? planId,
  }) async =>
      _plan;

  @override
  Future<List<String>> fetchAvailableModels(String address) async => const [];
}

PmPlan _runningPlan() => const PmPlan(
  planId: 'plan-live',
  rootConversationId: 'conv-root',
  parentConversationId: 'conv-root',
  projectPath: '/tmp/pm-live',
  goal: 'Thử tiến trình live',
  status: 'running',
  verificationSteps: [],
  tasks: [
    PmPlanTask(
      id: 'T1',
      title: 'Viết calc',
      role: 'backend',
      prompt: 'Viết calc.py',
      status: 'running',
      assignedModel: 'claude-cli:claude-haiku-5-5-high',
      taskId: 'task-1',
      childConversationId: 'child-1',
      wave: 0,
      scopeFiles: ['calc.py'],
      acceptanceCriteria: [],
      estimatedComplexity: 'small',
    ),
  ],
);

Map<String, dynamic> _event({
  String root = 'conv-root',
  String task = 'task-1',
  required String text,
  bool running = true,
}) => {
  'rootConversationId': root,
  'taskId': task,
  'conversationId': 'child-1',
  'streamingText': text,
  'activeStepType': 'text',
  'isRunning': running,
  'error': '',
};

/// Sự kiện stream được xử lý bất đồng bộ: cần thêm frame để dựng lại sheet
Future<void> _emit(
  WidgetTester tester,
  StreamController<dynamic> ctrl,
  Map<String, dynamic> event,
) async {
  ctrl.add(event);
  await tester.pump();
  await tester.pump();
}

void main() {
  testWidgets('tiến trình live của task đang chạy hiện trong sheet và cập nhật theo sự kiện', (
    tester,
  ) async {
    final ctrl = StreamController<dynamic>.broadcast();
    addTearDown(ctrl.close);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: PmPlanMapScreen(
          serverAddress: 'localhost:8787',
          initialPlan: _runningPlan(),
          repository: _FakeRepo(_runningPlan()),
          planStream: const Stream<dynamic>.empty(),
          childStream: ctrl.stream,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Chưa có sự kiện: mở sheet không có khối live
    await tester.tap(find.byKey(const ValueKey('pm-plan-node-T1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('pm-task-live')), findsNothing);

    // Sự kiện của lượt con: hiện khối live với đuôi văn bản
    await _emit(tester, ctrl, _event(text: 'Đang viết hàm cộng'));
    expect(find.byKey(const ValueKey('pm-task-live')), findsOneWidget);
    expect(find.text('Đang viết hàm cộng'), findsOneWidget);

    // Cập nhật tiếp: text mới thay text cũ
    await _emit(tester, ctrl, _event(text: 'Đã xong add(), đang viết test'));
    expect(find.text('Đã xong add(), đang viết test'), findsOneWidget);
    expect(find.text('Đang viết hàm cộng'), findsNothing);

    // Sự kiện của kế hoạch khác (root khác) bị bỏ qua
    await _emit(tester, ctrl, _event(root: 'conv-other', text: 'Không phải của kế hoạch này'));
    expect(find.text('Không phải của kế hoạch này'), findsNothing);
    expect(find.text('Đã xong add(), đang viết test'), findsOneWidget);

    // Lượt con xong: khối live biến mất (kết quả nằm ở tóm tắt task)
    await _emit(tester, ctrl, _event(text: 'Hoàn tất', running: false));
    expect(find.byKey(const ValueKey('pm-task-live')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('đang chạy nhưng chưa có văn bản thì hiện "Đang xử lý…"', (
    tester,
  ) async {
    final ctrl = StreamController<dynamic>.broadcast();
    addTearDown(ctrl.close);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: PmPlanMapScreen(
          serverAddress: 'localhost:8787',
          initialPlan: _runningPlan(),
          repository: _FakeRepo(_runningPlan()),
          planStream: const Stream<dynamic>.empty(),
          childStream: ctrl.stream,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('pm-plan-node-T1')));
    await tester.pumpAndSettle();

    await _emit(tester, ctrl, _event(text: '   '));
    expect(find.text('Đang xử lý…'), findsOneWidget);
  });

  test('PmChildStream.fromJson: thiếu taskId thì không gắn được vào task', () {
    expect(PmChildStream.fromJson({'streamingText': 'x'}), isNull);
    final s = PmChildStream.fromJson({
      'taskId': 'task-1',
      'rootConversationId': 'conv-root',
      'streamingText': 'abc',
      'isRunning': true,
    });
    expect(s, isNotNull);
    expect(s!.taskId, 'task-1');
    expect(s.isRunning, isTrue);
    expect(s.streamingText, 'abc');
  });
}
