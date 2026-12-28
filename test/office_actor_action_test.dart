import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/domain/office_scene.dart';
import 'package:muop_agent/features/office_map/presentation/office_map_view.dart';

PmPlan _plan(List<PmPlanTask> tasks) => PmPlan(
  planId: 'plan',
  rootConversationId: 'root',
  parentConversationId: 'parent',
  projectPath: '',
  goal: '',
  status: 'executing',
  tasks: tasks,
);

PmPlanTask _task(String id, {String status = 'running', String runtime = ''}) =>
    PmPlanTask(
      id: id,
      title: id,
      role: 'worker',
      prompt: '',
      status: status,
      taskId: runtime,
    );

PmChildStream _stream(
  String taskId, {
  String text = '',
  String step = '',
  bool running = true,
}) => PmChildStream(
  taskId: taskId,
  rootConversationId: 'root',
  streamingText: text,
  isRunning: running,
  activeStepType: step,
);

PmEvent _started(String taskId) => PmEvent(
  seq: 1,
  parentConversationId: 'parent',
  planId: 'plan',
  kind: 'task_started',
  taskId: taskId,
  payload: const {},
);

OfficeActor _actorOf(OfficeScene scene, String taskId) =>
    scene.actors.singleWhere((actor) => actor.taskId == taskId);

OfficeScene _derive(PmChildStream? stream, {String status = 'running'}) =>
    deriveOfficeScene(
      _plan([_task('a', status: status, runtime: 'rt-a')]),
      [_started('a')],
      live: {'rt-a': ?stream},
    );

void main() {
  group('hành động trên đầu worker lấy từ luồng live', () {
    test('nhãn cố định theo loại bước', () {
      expect(
        _actorOf(_derive(_stream('rt-a', step: 'thinking')), 'a').action,
        'Đang suy luận…',
      );
      expect(
        _actorOf(_derive(_stream('rt-a', step: 'tool_call')), 'a').action,
        'Đang gọi công cụ…',
      );
      expect(
        _actorOf(_derive(_stream('rt-a', step: 'tool')), 'a').action,
        'Đang gọi công cụ…',
      );
      expect(
        _actorOf(_derive(_stream('rt-a', step: 'background_wait')), 'a').action,
        'Đang chờ tác vụ nền…',
      );
    });

    test('văn bản đang stream: lấy dòng không rỗng cuối, gộp khoảng trắng', () {
      final scene = _derive(
        _stream(
          'rt-a',
          step: 'text',
          text: 'dòng đầu\n  Sửa   file\tlayout  \n\n',
        ),
      );
      expect(_actorOf(scene, 'a').action, 'Sửa file layout');
      expect(
        _actorOf(_derive(_stream('rt-a', step: 'text')), 'a').action,
        'Đang phản hồi…',
      );
    });

    test('dòng quá dài bị giới hạn độ dài trong dữ liệu', () {
      final scene = _derive(
        _stream('rt-a', step: 'text', text: List.filled(400, 'x').join()),
      );
      expect(_actorOf(scene, 'a').action.length, lessThanOrEqualTo(200));
    });

    test('không có luồng, luồng đã dừng hoặc task đã xong thì để trống', () {
      expect(_actorOf(_derive(null), 'a').action, isEmpty);
      expect(
        _actorOf(
          _derive(_stream('rt-a', step: 'thinking', running: false)),
          'a',
        ).action,
        isEmpty,
      );
      final done = _derive(
        _stream('rt-a', step: 'thinking'),
        status: 'completed',
      );
      expect(done.actors.where((actor) => actor.action.isNotEmpty), isEmpty);
    });
  });

  group('bong bóng hành động trên đầu', () {
    OfficeScene scene({
      required String action,
      OfficeActivity activity = OfficeActivity.working,
    }) => OfficeScene(
      actors: [
        const OfficeActor(
          id: 'manager',
          rank: OfficeRank.manager,
          taskId: '',
          title: 'Trưởng phòng',
          role: 'coordinator',
          model: '',
          provider: '',
          zone: OfficeZone.managerRoom,
          activity: OfficeActivity.idle,
          tone: OfficeTone.off,
        ),
        OfficeActor(
          id: 'task:a',
          rank: OfficeRank.staff,
          taskId: 'a',
          title: 'Việc A',
          role: 'worker',
          model: 'agy:gemini-4-neon-high',
          provider: 'agy',
          zone: OfficeZone.codingFloor,
          deskSlot: 0,
          activity: activity,
          tone: OfficeTone.on,
          action: action,
        ),
      ],
      lobbyQueueCount: 0,
      doneCount: 0,
      overflowCount: 0,
      runningCount: 1,
      totalCount: 1,
      planStatus: 'executing',
      locked: false,
      pendingDecision: false,
    );

    Future<void> pump(WidgetTester tester, OfficeScene scene, Size size) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(
            seedColor: kDefaultThemeSeed,
            brightness: Brightness.dark,
          ),
          home: MediaQuery(
            data: MediaQueryData(size: size, disableAnimations: true),
            child: Scaffold(
              body: OfficeMapView(scene: scene, onTaskTap: (_) {}),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    final bubble = find.byKey(const ValueKey('office-actor-action-task:a'));

    for (final size in const [Size(1280, 800), Size(360, 640)]) {
      testWidgets(
        'dòng dài chỉ một dòng, cắt bằng dấu chấm lửng (${size.width.toInt()}x${size.height.toInt()})',
        (tester) async {
          final longText =
              'Đang chỉnh sửa tệp ${List.filled(60, 'rất_dài').join('/')}';
          await pump(tester, scene(action: longText), size);

          expect(bubble, findsOneWidget);
          final text = tester.widget<Text>(
            find.descendant(of: bubble, matching: find.byType(Text)),
          );
          expect(text.data, longText);
          expect(text.maxLines, 1);
          expect(text.softWrap, isFalse);
          expect(text.overflow, TextOverflow.ellipsis);
          expect(tester.getSize(bubble).width, lessThanOrEqualTo(150));
          expect(tester.getSize(bubble).height, lessThan(24));
          expect(tester.takeException(), isNull);
        },
      );
    }

    testWidgets('chỉ hiện khi đang làm việc và có nội dung', (tester) async {
      const size = Size(1280, 800);
      await pump(tester, scene(action: ''), size);
      expect(bubble, findsNothing);

      await pump(
        tester,
        scene(
          action: 'Đang suy luận…',
          activity: OfficeActivity.awaitingReview,
        ),
        size,
      );
      expect(bubble, findsNothing);

      await pump(tester, scene(action: 'Đang suy luận…'), size);
      expect(bubble, findsOneWidget);
      expect(find.text('Đang suy luận…'), findsOneWidget);
    });
  });
}
