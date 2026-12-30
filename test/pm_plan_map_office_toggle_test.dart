import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/pm_event_log_sheet.dart';
import 'package:muop_agent/features/delegation/presentation/pm_plan_map_screen.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/presentation/office_map_view.dart';
import 'package:muop_agent/features/subagents/presentation/subagent_detail_view.dart';

const _toggle = ValueKey('pm-plan-map-view-toggle');
const _graph = ValueKey('pm-plan-map-viewer');
const _planId = 'plan-office';
const _conversationId = 'conversation-office';
const _taskId = 'T1';
const _taskTitle = 'Tích hợp sơ đồ PM';

Map<String, dynamic> _planJson(String taskStatus) => {
  'planId': _planId,
  'rootConversationId': _conversationId,
  'parentConversationId': _conversationId,
  'goal': 'Hiển thị tiến độ PM',
  'status': 'executing',
  'tasks': [
    {
      'id': _taskId,
      'taskId': 'worker-1',
      'title': _taskTitle,
      'role': 'frontend',
      'status': taskStatus,
    },
  ],
};

class _FakeRepository extends DelegationRepository {
  int planReads = 0;
  int eventReads = 0;
  Future<PmEventsResponse>? pendingEvents;

  @override
  Future<PmPlan?> fetchLatestPlan(
    String address, {
    String? parentConversationId,
    String? planId,
  }) async {
    planReads++;
    return PmPlan.fromJson(_planJson('queued'));
  }

  @override
  Future<PmEventsResponse> fetchEvents(
    String address, {
    required String parentConversationId,
  }) async {
    eventReads++;
    return await pendingEvents ?? const PmEventsResponse(ok: true);
  }

  @override
  Future<List<String>> fetchAvailableModels(String address) async => const [];
}

Widget _screen({
  required _FakeRepository repository,
  Stream<dynamic> plans = const Stream.empty(),
  Stream<dynamic> events = const Stream.empty(),
  Stream<dynamic> children = const Stream.empty(),
  bool reduceMotion = false,
}) => MaterialApp(
  theme: buildAppTheme(
    seedColor: kDefaultThemeSeed,
    brightness: Brightness.dark,
  ),
  builder: (context, child) => MediaQuery(
    data: MediaQuery.of(context).copyWith(disableAnimations: reduceMotion),
    child: child!,
  ),
  home: PmPlanMapScreen(
    serverAddress: '',
    initialPlan: PmPlan.fromJson(_planJson('queued')),
    repository: repository,
    planStream: plans,
    eventStream: events,
    childStream: children,
    connectEvents: const Stream.empty(),
  ),
);

void _setViewport(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Finder _segment(String label) =>
    find.descendant(of: find.byKey(_toggle), matching: find.text(label));

OfficeScene _scene(WidgetTester tester) =>
    tester.widget<OfficeMapView>(find.byType(OfficeMapView)).scene;

void main() {
  for (final size in const [Size(1280, 800), Size(360, 640)]) {
    testWidgets('chuyển Đồ thị và Văn phòng tại ${size.width}×${size.height}', (
      tester,
    ) async {
      _setViewport(tester, size);
      final reducedMotion = size.width == 360;
      final plans = StreamController<dynamic>.broadcast();
      final events = StreamController<dynamic>.broadcast();
      final children = StreamController<dynamic>.broadcast();
      addTearDown(plans.close);
      addTearDown(events.close);
      addTearDown(children.close);
      final repository = _FakeRepository();

      await tester.pumpWidget(
        _screen(
          repository: repository,
          plans: plans.stream,
          events: events.stream,
          children: children.stream,
          reduceMotion: reducedMotion,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(_graph), findsOneWidget);
      expect(find.byType(OfficeMapView), findsNothing);
      // Header không còn công tắc phân đoạn; chỉ có nút 'Văn phòng' ở góc trái dưới.
      expect(find.byType(SegmentedButton<Object?>), findsNothing);
      expect(_segment('Văn phòng'), findsOneWidget);
      expect(_segment('Đồ thị'), findsNothing);
      final graphCamera = tester
          .widget<InteractiveViewer>(find.byKey(_graph))
          .transformationController!;
      final graphTransform = graphCamera.value.clone();

      await tester.tap(_segment('Văn phòng'));
      await tester.pump();
      final office = find.byType(OfficeMapView);
      expect(office, findsOneWidget);
      final fade = find.ancestor(
        of: office,
        matching: find.byWidgetPredicate(
          (widget) => widget is FadeTransition && widget.opacity.value < 1,
        ),
      );
      if (reducedMotion) {
        expect(fade, findsNothing);
      } else {
        expect(tester.widget<FadeTransition>(fade).opacity.value, 0);
      }
      await tester.pumpAndSettle();
      expect(find.byKey(_graph), findsNothing);
      expect(find.text('Trưởng phòng'), findsWidgets);
      expect(find.text('Chat đang khoá vì kế hoạch đang chạy'), findsOneWidget);
      expect(_scene(tester).lobbyQueueCount, 1);

      plans.add({'plan': _planJson('running')});
      await tester.pump();
      await tester.pump();
      expect(_scene(tester).lobbyQueueCount, 0);
      expect(_scene(tester).runningCount, 1);

      events.add({
        'parentConversationId': _conversationId,
        'event': {
          'seq': 1,
          'planId': _planId,
          'parentConversationId': _conversationId,
          'kind': 'task_started',
          'payload': {'planTaskId': _taskId},
        },
      });
      children.add({
        'rootConversationId': _conversationId,
        'taskId': 'worker-1',
        'model': 'codex:gpt',
        'isRunning': true,
      });
      await tester.pump();
      await tester.pump();
      final worker = _scene(tester).actors
          .singleWhere((a) => a.taskId == _taskId);
      expect(worker.activity, OfficeActivity.working);
      expect(worker.model, 'codex:gpt');
      expect(repository.planReads, 1);
      expect(repository.eventReads, 1);

      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('office-actor-paint-task:T1')),
      );
      await tester.pumpAndSettle();
      final detail = tester.widget<SubagentDetailView>(
        find.byType(SubagentDetailView),
      );
      expect(detail.source.planId, _planId);
      expect(detail.source.planTaskId, _taskId);
      await tester.tap(find.byKey(const Key('subagent-detail-close')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('office-hud-events-button')));
      await tester.pumpAndSettle();
      final log = tester.widget<PmEventLogSheet>(find.byType(PmEventLogSheet));
      expect(log.planId, _planId);
      expect(log.initialEvents.single.kind, 'task_started');
      Navigator.of(tester.element(find.byType(PmEventLogSheet))).pop();
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('office-hud-graph-button')));
      await tester.pumpAndSettle();
      expect(office, findsNothing);
      expect(find.byKey(_graph), findsOneWidget);
      expect(find.byKey(const ValueKey('pm-plan-node-T1')), findsOneWidget);
      expect(graphCamera.value, graphTransform);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'nút Văn phòng nằm góc trái dưới của đồ thị, header không có công tắc',
    (tester) async {
      for (final size in const [Size(360, 568), Size(1280, 800)]) {
        _setViewport(tester, size);
        // Gỡ cây cũ để mỗi kích thước bắt đầu lại từ chế độ Đồ thị.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(
          _screen(repository: _FakeRepository(), reduceMotion: true),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(_graph), findsOneWidget);
        expect(find.byType(PopupMenuButton<Object?>), findsNothing);

        final button = tester.getRect(find.byKey(_toggle));
        final screen = tester.getRect(find.byType(Scaffold).first);
        expect(
          button.left,
          lessThan(screen.left + 48),
          reason: '$size: sát trái',
        );
        expect(
          button.bottom,
          greaterThan(screen.bottom - 48),
          reason: '$size: sát đáy',
        );

        await tester.tap(find.byKey(_toggle));
        await tester.pumpAndSettle();
        expect(find.byType(OfficeMapView), findsOneWidget);
        expect(
          find.byKey(const ValueKey('office-hud-graph-button')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets('Văn phòng hiển thị trạng thái đối soát từ màn PM', (
    tester,
  ) async {
    _setViewport(tester, const Size(360, 640));
    final pending = Completer<PmEventsResponse>();
    final repository = _FakeRepository()..pendingEvents = pending.future;
    await tester.pumpWidget(
      _screen(repository: repository, reduceMotion: true),
    );
    await tester.pump();

    await tester.tap(_segment('Văn phòng'));
    await tester.pump();
    expect(find.text('Đang tải sơ đồ văn phòng…'), findsOneWidget);

    pending.complete(
      const PmEventsResponse(
        ok: false,
        error: 'Không tải được nhật ký sự kiện PM.',
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const ValueKey('office-loading-state')), findsNothing);
    expect(find.text('Không tải được nhật ký sự kiện PM.'), findsOneWidget);

    repository.pendingEvents = null;
    await tester.tap(find.byTooltip('Làm mới từ máy chủ'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('office-error-state')), findsNothing);
    expect(repository.eventReads, 2);
    expect(tester.takeException(), isNull);
  });
}
