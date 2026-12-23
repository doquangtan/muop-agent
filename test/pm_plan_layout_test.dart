import 'dart:async';

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/pm_plan_layout.dart';
import 'package:muop_agent/features/delegation/presentation/pm_plan_map_screen.dart';
import 'package:muop_agent/features/subagents/domain/subagent_detail_models.dart';

Map<String, dynamic> _task(
  String id,
  int wave, [
  List<String> deps = const [],
  String status = 'completed',
]) => {
  'id': id,
  'title': 'Công việc $id',
  'wave': wave,
  'dependsOn': deps,
  'status': status,
};

Map<String, dynamic> _plan(List<Map<String, dynamic>> tasks) => {
  'planId': 'p',
  'parentConversationId': 'c',
  'goal': 'Kế hoạch',
  'status': 'executing',
  'tasks': tasks,
};

Map<String, dynamic> _replace(String old, String next, int seq) => {
  'seq': seq,
  'planId': 'p',
  'parentConversationId': 'c',
  'kind': 'task_superseded',
  'payload': {'planTaskId': old, 'replacementPlanTaskId': next},
};

final _example = PmPlan.fromJson(
  _plan([
    _task('T1', 0),
    _task('T2', 1, ['T1']),
    _task('T3', 1, ['T1']),
    _task('T5', 1, ['T1'], 'superseded'),
    _task('T4', 2, ['T2', 'T3'], 'running'),
    _task('T6', 2, ['T1', 'T3']),
    _task('T7', 3, ['T4', 'T5b', 'T6'], 'superseded'),
    _task('T8', 3, ['T4', 'T5b', 'T6'], 'superseded'),
    _task('T5b', 1, ['T1']),
    _task('T7b', 3, ['T4', 'T5b', 'T6'], 'planned'),
    _task('T8b', 4, ['T4', 'T5b', 'T6', 'T7b'], 'planned'),
  ]),
);
final _events = [
  for (final i in [5, 7, 8]) PmEvent.fromJson(_replace('T$i', 'T${i}b', i)),
];

class _Repo extends DelegationRepository {
  _Repo(this.plan);
  final PmPlan plan;
  @override
  Future<PmPlan?> fetchLatestPlan(
    String address, {
    String? parentConversationId,
    String? planId,
  }) async => plan;
  @override
  Future<PmEventsResponse> fetchEvents(
    String address, {
    required String parentConversationId,
  }) async => PmEventsResponse(ok: true, events: _events);
  @override
  Future<List<String>> fetchAvailableModels(String address) async => const [];
}

PmPlanEdgePainter _painter(WidgetTester tester) => tester
    .widgetList<CustomPaint>(find.byType(CustomPaint))
    .map((w) => w.painter)
    .whereType<PmPlanEdgePainter>()
    .single;

void main() {
  test('Đúng các cạnh phụ thuộc, chỉ việc lá hiện tại nối tới kiểm chứng', () {
    final layout = PmPlanLayout(_example, _events);
    final rects = {
      'goal': layout.goal,
      ...layout.nodes,
      'verify': layout.verify,
    };
    String at(Offset point) => rects.entries
        .singleWhere((e) => e.value.inflate(0.01).contains(point))
        .key;
    expect(
      layout.edges
          .where((e) => !e.replacement)
          .map((e) => '${at(e.start)}→${at(e.end)}'),
      unorderedEquals([
        'goal→T1',
        'T1→T2',
        'T1→T3',
        'T1→T5b',
        'T1→T6',
        'T2→T4',
        'T3→T4',
        'T3→T6',
        for (final id in ['T4', 'T5b', 'T6']) ...['$id→T7b', '$id→T8b'],
        'T7b→T8b',
        'T8b→verify',
      ]),
    );
    expect(
      layout.edges
          .where((e) => e.replacement)
          .map((e) => '${at(e.start)}→${at(e.end)}'),
      unorderedEquals(['T5→T5b', 'T7→T7b', 'T8→T8b']),
    );
    final incoming = layout.edges.where(
      (e) => at(e.end) == 'T8b' && !e.replacement,
    );
    expect(incoming.map((e) => e.end).toSet(), hasLength(4));
    expect(incoming.map((e) => e.track?.entryX).nonNulls.toSet(), hasLength(3));
    for (final edge in layout.edges.where((e) => e.replacement)) {
      expect(edge.start.dx, edge.end.dx);
      expect(edge.start.dy, greaterThan(edge.end.dy));
      expect(
        rects.values.any((rect) => rect.contains((edge.start + edge.end) / 2)),
        isFalse,
      );
    }
  });

  test('Cạnh vượt wave và nhánh kết thúc sớm đi ngoài các thẻ', () {
    final plan = PmPlan.fromJson(
      _plan([
        _task('A', 0),
        _task('B', 0),
        _task('C', 1, ['A']),
        _task('D', 2, ['A', 'C']),
      ]),
    );
    final layout = PmPlanLayout(plan, []);
    final across = layout.edges.where((e) => e.track != null);
    expect(across, hasLength(2));
    expect(across.map((e) => e.track!.y).toSet(), hasLength(2));
    for (final edge in across) {
      final y = edge.track!.y;
      expect(y, inExclusiveRange(0, layout.size.height));
      for (final rect in layout.nodes.values) {
        expect(y < rect.top || y > rect.bottom, isTrue);
      }
    }
  });

  test(
    'Chuỗi thay thế khác wave, thiếu sự kiện hoặc sự kiện của kế hoạch khác',
    () {
      final plan = PmPlan.fromJson(
        _plan([
          _task('A', 0, [], 'superseded'),
          _task('B', 1, ['D'], 'superseded'),
          _task('C', 0),
          _task('D', 0),
        ]),
      );
      final layout = PmPlanLayout(plan, [
        PmEvent.fromJson(_replace('B', 'C', 2)),
        PmEvent.fromJson(_replace('A', 'B', 1)),
      ]);
      expect(
        layout.nodes['A']!.topCenter.dx,
        layout.nodes['C']!.bottomCenter.dx,
      );
      expect(layout.nodes['A']!.top, greaterThan(layout.nodes['B']!.bottom));
      expect(layout.nodes['B']!.top, greaterThan(layout.nodes['C']!.bottom));
      expect(layout.edges.where((e) => e.replacement), hasLength(2));
      final missing = PmPlanLayout(plan, [
        PmEvent.fromJson({..._replace('A', 'C', 3), 'planId': 'other'}),
      ]);
      expect(missing.nodes, hasLength(4));
      expect(missing.edges, hasLength(4));
      expect(missing.edges.any((e) => e.replacement), isFalse);
    },
  );

  testWidgets('Mở lại sơ đồ khôi phục ba cặp thay thế từ nhật ký', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: PmPlanMapScreen(
          serverAddress: 'localhost',
          initialPlan: _example,
          repository: _Repo(_example),
          planStream: const Stream.empty(),
          childStream: const Stream.empty(),
          eventStream: const Stream.empty(),
          connectEvents: const Stream.empty(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(_painter(tester).edges.where((e) => e.replacement), hasLength(3));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Hover chỉ sáng các nhánh từ gốc tới thẻ, gồm cả đường thay thế',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: PmPlanMapScreen(
            serverAddress: 'localhost',
            initialPlan: _example,
            repository: _Repo(_example),
            planStream: const Stream.empty(),
            childStream: const Stream.empty(),
            eventStream: const Stream.empty(),
            connectEvents: const Stream.empty(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(5, 5));
      addTearDown(mouse.removePointer);
      Future<void> hover(Finder card) async {
        await mouse.moveTo(tester.getCenter(card));
        await tester.pump();
      }

      Iterable<String> lines() =>
          _painter(tester).highlighted
              .map((edge) => "${edge.from ?? 'goal'}→${edge.to ?? 'verify'}");
      final idle = _painter(tester);
      expect(lines(), isEmpty);
      await hover(find.byKey(const ValueKey('pm-plan-node-T4')));
      expect(
        lines(),
        unorderedEquals(['goal→T1', 'T1→T2', 'T1→T3', 'T2→T4', 'T3→T4']),
      );
      expect(_painter(tester).shouldRepaint(idle), isTrue);
      await hover(find.byKey(const ValueKey('pm-plan-node-T6')));
      expect(lines(), unorderedEquals(['goal→T1', 'T1→T3', 'T1→T6', 'T3→T6']));
      for (final id in ['T5', 'T5b']) {
        await hover(find.byKey(ValueKey('pm-plan-node-$id')));
        expect(lines(), unorderedEquals(['goal→T1', 'T1→T5b', 'T5→T5b']));
      }
      await hover(find.text('KIỂM CHỨNG PM'));
      expect(lines(), hasLength(idle.edges.length));
      await hover(find.text('MỤC TIÊU CHÍNH'));
      expect(lines(), ['goal→T1']);
      await mouse.moveTo(const Offset(5, 5));
      await tester.pump();
      expect(lines(), isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  test('Nhãn chi tiết việc chưa chạy phụ thuộc trạng thái kế hoạch', () {
    for (final status in ['pending_approval', 'approved', 'executing']) {
      final plan = PmPlan.fromJson({
        ..._plan([_task('T', 0, [], 'planned')]),
        'status': status,
      });
      final detail = SubagentDetail.fromPmTask(plan, plan.tasks.single);
      expect(
        detail.statusLabel,
        status == 'pending_approval' ? 'CHỜ DUYỆT' : 'CHỜ CHẠY',
      );
    }
  });

  for (final size in [const Size(1400, 900), const Size(360, 640)]) {
    testWidgets('Kế hoạch được duyệt, việc sau chờ chạy rồi chạy $size', (
      tester,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      final plans = StreamController<dynamic>.broadcast();
      addTearDown(plans.close);
      Map<String, dynamic> update(String status, String taskStatus) => {
        ..._plan([
          _task('A', 0, [], status == 'executing' ? 'running' : 'planned'),
          _task('B', 1, ['A'], taskStatus),
        ]),
        'status': status,
      };
      final initial = PmPlan.fromJson(update('pending_approval', 'planned'));
      await tester.pumpWidget(
        MaterialApp(
          home: PmPlanMapScreen(
            serverAddress: 'localhost',
            initialPlan: initial,
            repository: _Repo(initial),
            planStream: plans.stream,
            childStream: const Stream.empty(),
            eventStream: const Stream.empty(),
            connectEvents: const Stream.empty(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      String? label(String id) => tester
          .widget<Text>(find.byKey(ValueKey('pm-plan-node-status-$id')))
          .data;
      expect(label('B'), 'Chờ duyệt');
      for (final (status, taskStatus, expected) in [
        ('approved', 'planned', 'Chờ chạy'),
        ('executing', 'planned', 'Chờ chạy'),
        ('executing', 'queued', 'Đang xếp hàng'),
        ('executing', 'running', 'Đang chạy'),
      ]) {
        plans.add({'plan': update(status, taskStatus)});
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(label('B'), expected);
        if (status == 'executing') expect(label('A'), 'Đang chạy');
      }
      expect(tester.takeException(), isNull);
    });
    testWidgets(
      'Vẽ lại khi đổi phụ thuộc cùng số cạnh và nhận thay thế qua socket $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        final plans = StreamController<dynamic>.broadcast();
        final events = StreamController<dynamic>.broadcast();
        addTearDown(plans.close);
        addTearDown(events.close);
        Map<String, dynamic> swap(String dep) => _plan([
          _task('A', 0),
          _task('B', 0),
          _task('C', 1, [dep]),
        ]);
        final initial = PmPlan.fromJson(swap('A'));
        await tester.pumpWidget(
          MaterialApp(
            home: PmPlanMapScreen(
              serverAddress: 'localhost',
              initialPlan: initial,
              repository: _Repo(initial),
              planStream: plans.stream,
              childStream: const Stream.empty(),
              eventStream: events.stream,
              connectEvents: const Stream.empty(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final before = _painter(tester);
        plans.add({'plan': swap('B')});
        await tester.pumpAndSettle();
        expect(_painter(tester).edges, hasLength(before.edges.length));
        expect(_painter(tester).shouldRepaint(before), isTrue);
        events.add({
          'parentConversationId': 'c',
          'event': _replace('B', 'X', 10),
        });
        await tester.pumpAndSettle();
        expect(_painter(tester).edges.any((e) => e.replacement), isFalse);
        plans.add({
          'plan': _plan([
            _task('A', 0),
            _task('B', 0, [], 'superseded'),
            _task('C', 1, ['X']),
            _task('X', 0),
          ]),
        });
        await tester.pumpAndSettle();
        expect(
          _painter(tester).edges.where((e) => e.replacement),
          hasLength(1),
        );
        expect(tester.takeException(), isNull);
      },
    );
  }
}
