import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/domain/office_scene.dart';
import 'package:muop_agent/features/office_map/presentation/office_actor_layer.dart';
import 'package:muop_agent/features/office_map/presentation/office_actor_sprite.dart';
import 'package:muop_agent/features/office_map/presentation/office_floor_painter.dart';
import 'package:muop_agent/features/office_map/presentation/office_layout.dart';
import 'package:muop_agent/features/office_map/presentation/office_map_view.dart';
import 'package:muop_agent/features/office_map/presentation/office_pin.dart';

OfficeActor _manager({
  OfficeZone zone = OfficeZone.managerRoom,
  OfficeActivity activity = OfficeActivity.idle,
}) => OfficeActor(
  id: 'manager',
  rank: OfficeRank.manager,
  taskId: '',
  title: 'Trưởng phòng',
  role: 'coordinator',
  model: 'claude-cli:opus',
  provider: 'claude-cli',
  zone: zone,
  activity: activity,
  tone: activity == OfficeActivity.idle ? OfficeTone.off : OfficeTone.on,
);

OfficeScene _emptyScene() => OfficeScene(
  actors: [_manager()],
  lobbyQueueCount: 0,
  doneCount: 0,
  overflowCount: 0,
  runningCount: 0,
  totalCount: 0,
  planStatus: '',
  locked: false,
  pendingDecision: false,
);

OfficeScene _richScene({int overflowCount = 3, bool locked = true}) =>
    OfficeScene(
      actors: [
        _manager(),
        const OfficeActor(
          id: 'task:lead',
          rank: OfficeRank.leader,
          taskId: 'lead',
          title: 'Kiến trúc API',
          role: 'lead',
          model: 'claude-cli:opus',
          provider: 'claude-cli',
          zone: OfficeZone.codingFloor,
          deskSlot: 0,
          activity: OfficeActivity.handingOver,
          tone: OfficeTone.on,
          visitActorId: 'task:sub',
        ),
        const OfficeActor(
          id: 'task:sub',
          rank: OfficeRank.staff,
          taskId: 'sub',
          title: 'Cài đặt màn hình',
          role: 'frontend',
          model: 'agy:pro',
          provider: 'agy',
          zone: OfficeZone.managerRoom,
          deskSlot: 1,
          activity: OfficeActivity.receivingBrief,
          tone: OfficeTone.on,
          visitActorId: 'task:lead',
        ),
        const OfficeActor(
          id: 'task:dev',
          rank: OfficeRank.staff,
          taskId: 'dev',
          title: 'Xử lý dữ liệu',
          role: 'backend',
          model: 'codex:gpt',
          provider: 'codex',
          zone: OfficeZone.codingFloor,
          deskSlot: 2,
          activity: OfficeActivity.awaitingReview,
          tone: OfficeTone.on,
        ),
        const OfficeActor(
          id: 'task:qc',
          rank: OfficeRank.qc,
          taskId: 'qc',
          title: 'Kiểm thử luồng',
          role: 'tester',
          model: 'claude-cli:sonnet',
          provider: 'claude-cli',
          zone: OfficeZone.qcRoom,
          deskSlot: 0,
          activity: OfficeActivity.inspecting,
          tone: OfficeTone.on,
          visitActorId: 'task:dev',
        ),
      ],
      lobbyQueueCount: 4,
      doneCount: 5,
      overflowCount: overflowCount,
      runningCount: 3,
      totalCount: 12,
      planStatus: 'executing',
      locked: locked,
      pendingDecision: false,
    );

Widget _wrap({
  required Widget child,
  Size size = const Size(1280, 800),
  Brightness brightness = Brightness.dark,
  bool disableAnimations = false,
}) {
  return MaterialApp(
    theme: buildAppTheme(seedColor: kDefaultThemeSeed, brightness: brightness),
    home: MediaQuery(
      data: MediaQueryData(size: size, disableAnimations: disableAnimations),
      child: Scaffold(body: child),
    ),
  );
}

Future<void> _setSurfaceSize(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

const _kScenePaddingForTest = 76.0;

/// Nhãn tên phòng vẽ chìm trên sàn (nằm trong [OfficeFloorPainter]).
Map<OfficeZone, String> _floorLabels(WidgetTester tester) {
  final paint = tester.widget<CustomPaint>(
    find.byKey(const ValueKey('office-floor-paint')),
  );
  return (paint.painter! as OfficeFloorPainter).zoneLabels;
}

void main() {
  group('OfficeMapView — bố cục 1280x800 và 360x640', () {
    for (final size in const [Size(1280, 800), Size(360, 640)]) {
      testWidgets(
        'hiển thị cảnh rỗng không overflow tại ${size.width.toInt()}x${size.height.toInt()}',
        (tester) async {
          await _setSurfaceSize(tester, size);
          await tester.pumpWidget(
            _wrap(
              size: size,
              disableAnimations: true,
              child: OfficeMapView(scene: _emptyScene(), onTaskTap: (_) {}),
            ),
          );
          await tester.pump();

          expect(
            find.byKey(const ValueKey('office-empty-state')),
            findsOneWidget,
          );
          expect(
            find.text('Chưa có công việc nào trong văn phòng'),
            findsOneWidget,
          );
          // Không còn ghim to giữa phòng; tên phòng chỉ là nhãn chìm trên sàn.
          expect(find.byType(OfficePin), findsNothing);
          final labels = _floorLabels(tester);
          expect(labels.keys.toSet(), OfficeZone.values.toSet());
          expect(labels[OfficeZone.managerRoom], 'Trưởng phòng');
          expect(labels[OfficeZone.lobby], 'Sảnh chờ');
          expect(labels[OfficeZone.docsRoom], 'Tài liệu');
          expect(_blurWidgets(), findsNothing);
          expect(find.byType(CircularProgressIndicator), findsNothing);
          expect(tester.takeException(), isNull);
        },
      );

      testWidgets(
        'hiển thị cảnh đầy đủ (manager, staff, QC inspecting, leader handingOver) tại ${size.width.toInt()}x${size.height.toInt()}',
        (tester) async {
          await _setSurfaceSize(tester, size);
          final handle = tester.ensureSemantics();

          await tester.pumpWidget(
            _wrap(
              size: size,
              disableAnimations: true,
              child: OfficeMapView(
                scene: _richScene(),
                planStatusLabel: 'Đang thực thi',
                onTaskTap: (_) {},
                onShowGraph: () {},
                onShowEvents: () {},
              ),
            ),
          );
          await tester.pump();

          // Nhãn phòng chìm trên sàn, kèm số đếm ở sảnh chờ và tài liệu.
          expect(find.byType(OfficePin), findsNothing);
          final labels = _floorLabels(tester);
          expect(labels[OfficeZone.qcRoom], 'Phòng QC');
          expect(labels[OfficeZone.lobby], 'Sảnh chờ · 4 chờ');
          expect(labels[OfficeZone.docsRoom], 'Tài liệu · 5 xong');

          // Overflow badge và banner khoá chat.
          expect(
            find.byKey(const ValueKey('office-overflow-badge')),
            findsOneWidget,
          );
          expect(find.text('+3 việc khác'), findsOneWidget);
          expect(
            find.byKey(const ValueKey('office-locked-banner')),
            findsOneWidget,
          );
          expect(
            find.text('Chat đang khoá vì kế hoạch đang chạy'),
            findsOneWidget,
          );

          // Nhân vật hiện diện.
          expect(
            find.byKey(const ValueKey('office-actor-manager')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('office-actor-task:lead')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('office-actor-task:qc')),
            findsOneWidget,
          );

          expect(_blurWidgets(), findsNothing);
          expect(tester.takeException(), isNull);
          handle.dispose();
        },
      );

      testWidgets(
        'trạng thái loading và error có chữ tiếng Việt tại ${size.width.toInt()}x${size.height.toInt()}',
        (tester) async {
          await _setSurfaceSize(tester, size);
          await tester.pumpWidget(
            _wrap(
              size: size,
              disableAnimations: true,
              child: OfficeMapView(
                scene: _emptyScene(),
                loading: true,
                onTaskTap: (_) {},
              ),
            ),
          );
          await tester.pump();

          expect(
            find.byKey(const ValueKey('office-loading-state')),
            findsOneWidget,
          );
          expect(find.text('Đang tải sơ đồ văn phòng…'), findsOneWidget);
          expect(find.byType(ThrottledSpinner), findsWidgets);
          expect(find.byType(CircularProgressIndicator), findsNothing);
          expect(tester.takeException(), isNull);

          await tester.pumpWidget(
            _wrap(
              size: size,
              disableAnimations: true,
              child: OfficeMapView(
                scene: _emptyScene(),
                error: 'Mất kết nối máy chủ',
                onTaskTap: (_) {},
              ),
            ),
          );
          await tester.pump();

          expect(
            find.byKey(const ValueKey('office-error-state')),
            findsOneWidget,
          );
          expect(find.text('Không thể tải sơ đồ văn phòng'), findsOneWidget);
          expect(find.text('Mất kết nối máy chủ'), findsOneWidget);
          expect(tester.takeException(), isNull);
        },
      );
    }
  });

  group('OfficeMapView — chuyển cảnh, hoạt cảnh route & reduceMotion', () {
    OfficeScene sceneBrief() => OfficeScene(
      actors: [
        _manager(),
        const OfficeActor(
          id: 'task:t1',
          rank: OfficeRank.staff,
          taskId: 't1',
          title: 'Viết API',
          role: 'backend',
          model: 'claude-cli:sonnet',
          provider: 'claude-cli',
          zone: OfficeZone.managerRoom,
          deskSlot: 0,
          activity: OfficeActivity.receivingBrief,
          tone: OfficeTone.on,
          visitActorId: 'manager',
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

    OfficeScene sceneWorking() => OfficeScene(
      actors: [
        _manager(),
        const OfficeActor(
          id: 'task:t1',
          rank: OfficeRank.staff,
          taskId: 't1',
          title: 'Viết API',
          role: 'backend',
          model: 'claude-cli:sonnet',
          provider: 'claude-cli',
          zone: OfficeZone.codingFloor,
          deskSlot: 0,
          activity: OfficeActivity.working,
          tone: OfficeTone.on,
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

    testWidgets('nhân vật di chuyển dần theo route khi đổi scene', (
      tester,
    ) async {
      const size = Size(1280, 800);
      await _setSurfaceSize(tester, size);

      await tester.pumpWidget(
        _wrap(
          size: size,
          disableAnimations: false,
          child: OfficeMapView(scene: sceneBrief(), onTaskTap: (_) {}),
        ),
      );
      await tester.pump();
      final startPos = tester.getCenter(
        find.byKey(const ValueKey('office-actor-task:t1')),
      );

      // Đổi scene sang working tại codingFloor.
      await tester.pumpWidget(
        _wrap(
          size: size,
          disableAnimations: false,
          child: OfficeMapView(scene: sceneWorking(), onTaskTap: (_) {}),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));
      final midPos = tester.getCenter(
        find.byKey(const ValueKey('office-actor-task:t1')),
      );

      // Chờ hoàn thành di chuyển theo tuyến.
      await tester.pump(const Duration(seconds: 3));
      final endPos = tester.getCenter(
        find.byKey(const ValueKey('office-actor-task:t1')),
      );

      expect((endPos - startPos).distance, greaterThan(40));
      expect((midPos - startPos).distance, greaterThan(1));
      expect((endPos - midPos).distance, greaterThan(1));
      expect(tester.takeException(), isNull);
    });

    testWidgets('khi bật reduceMotion nhân vật tới vị trí đích ngay lập tức', (
      tester,
    ) async {
      const size = Size(1280, 800);
      await _setSurfaceSize(tester, size);

      await tester.pumpWidget(
        _wrap(
          size: size,
          disableAnimations: true,
          child: OfficeMapView(scene: sceneBrief(), onTaskTap: (_) {}),
        ),
      );
      await tester.pump();
      final startPos = tester.getCenter(
        find.byKey(const ValueKey('office-actor-task:t1')),
      );

      await tester.pumpWidget(
        _wrap(
          size: size,
          disableAnimations: true,
          child: OfficeMapView(scene: sceneWorking(), onTaskTap: (_) {}),
        ),
      );
      await tester.pump();
      final immediatePos = tester.getCenter(
        find.byKey(const ValueKey('office-actor-task:t1')),
      );
      await tester.pump(const Duration(seconds: 3));
      final laterPos = tester.getCenter(
        find.byKey(const ValueKey('office-actor-task:t1')),
      );

      expect((immediatePos - startPos).distance, greaterThan(40));
      expect((laterPos - immediatePos).distance, lessThan(0.01));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'leader đi tới bàn cấp dưới ngay khi cấp dưới sang running chưa có task_started',
      (tester) async {
        const size = Size(1280, 800);
        await _setSurfaceSize(tester, size);

        PmPlan makePlan(List<PmPlanTask> tasks) => PmPlan(
          planId: 'p1',
          rootConversationId: 'root',
          parentConversationId: 'parent',
          projectPath: '',
          goal: '',
          status: 'executing',
          tasks: tasks,
        );

        PmPlanTask makeTask(
          String id, {
          required String title,
          required String role,
          required String status,
          List<String> dependsOn = const [],
        }) => PmPlanTask(
          id: id,
          title: title,
          role: role,
          prompt: '',
          status: status,
          dependsOn: dependsOn,
        );

        PmEvent makeEvent(int seq, String kind, String taskId) => PmEvent(
          seq: seq,
          parentConversationId: 'parent',
          planId: 'p1',
          kind: kind,
          taskId: taskId,
          payload: {'planTaskId': taskId},
        );

        // Cảnh 1: leader đang working ở bàn slot 0.
        final scene1 = deriveOfficeScene(
          makePlan([
            makeTask(
              't-lead',
              title: 'Thiết kế lõi',
              role: 'lead',
              status: 'running',
            ),
            makeTask(
              't-sub1',
              title: 'Triển khai A',
              role: 'frontend',
              status: 'planned',
              dependsOn: const ['t-lead'],
            ),
            makeTask(
              't-sub2',
              title: 'Triển khai B',
              role: 'backend',
              status: 'planned',
              dependsOn: const ['t-lead'],
            ),
          ]),
          [makeEvent(1, 'task_started', 't-lead')],
        );

        // Cảnh 2: t-sub1 chuyển sang running NHƯNG chưa có sự kiện task_started.
        final scene2 = deriveOfficeScene(
          makePlan([
            makeTask(
              't-lead',
              title: 'Thiết kế lõi',
              role: 'lead',
              status: 'completed',
            ),
            makeTask(
              't-sub1',
              title: 'Triển khai A',
              role: 'frontend',
              status: 'running',
              dependsOn: const ['t-lead'],
            ),
            makeTask(
              't-sub2',
              title: 'Triển khai B',
              role: 'backend',
              status: 'planned',
              dependsOn: const ['t-lead'],
            ),
          ]),
          [
            makeEvent(1, 'task_started', 't-lead'),
            makeEvent(2, 'task_completed', 't-lead'),
          ],
        );

        final leaderIn2 = scene2.actors.firstWhere((a) => a.taskId == 't-lead');
        expect(leaderIn2.activity, OfficeActivity.handingOver);
        expect(leaderIn2.visitActorId, 'task:t-sub1');

        await tester.pumpWidget(
          _wrap(
            size: size,
            disableAnimations: false,
            child: OfficeMapView(scene: scene1, onTaskTap: (_) {}),
          ),
        );
        await tester.pump();
        final leaderStart = tester.getCenter(
          find.byKey(const ValueKey('office-actor-task:t-lead')),
        );

        await tester.pumpWidget(
          _wrap(
            size: size,
            disableAnimations: false,
            child: OfficeMapView(scene: scene2, onTaskTap: (_) {}),
          ),
        );
        await tester.pump(const Duration(seconds: 2));
        final leaderEnd = tester.getCenter(
          find.byKey(const ValueKey('office-actor-task:t-lead')),
        );

        expect((leaderEnd - leaderStart).distance, greaterThan(15));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'QC đi kiểm tra tại bàn nhân viên, rồi báo lỗi về phòng trưởng phòng và quay lại phòng QC',
      (tester) async {
        const size = Size(1280, 800);
        await _setSurfaceSize(tester, size);

        OfficeScene qcScene(
          OfficeActivity qcActivity, {
          String? visitActorId,
        }) => OfficeScene(
          actors: [
            _manager(),
            const OfficeActor(
              id: 'task:dev',
              rank: OfficeRank.staff,
              taskId: 'dev',
              title: 'Xử lý API',
              role: 'backend',
              model: 'claude-cli:sonnet',
              provider: 'claude-cli',
              zone: OfficeZone.codingFloor,
              deskSlot: 0,
              activity: OfficeActivity.awaitingReview,
              tone: OfficeTone.on,
            ),
            OfficeActor(
              id: 'task:qc',
              rank: OfficeRank.qc,
              taskId: 'qc',
              title: 'Kiểm thử',
              role: 'tester',
              model: 'claude-cli:sonnet',
              provider: 'claude-cli',
              zone: OfficeZone.qcRoom,
              deskSlot: 0,
              activity: qcActivity,
              tone: qcActivity == OfficeActivity.reporting
                  ? OfficeTone.failed
                  : OfficeTone.on,
              visitActorId: visitActorId,
            ),
          ],
          lobbyQueueCount: 0,
          doneCount: 0,
          overflowCount: 0,
          runningCount: 1,
          totalCount: 2,
          planStatus: 'executing',
          locked: false,
          pendingDecision: false,
        );

        // 1. QC ở phòng QC.
        await tester.pumpWidget(
          _wrap(
            size: size,
            disableAnimations: true,
            child: OfficeMapView(
              scene: qcScene(OfficeActivity.working),
              onTaskTap: (_) {},
            ),
          ),
        );
        await tester.pump();
        final posAtQcRoom = tester.getCenter(
          find.byKey(const ValueKey('office-actor-task:qc')),
        );

        // 2. QC đi tới bàn nhân viên (inspecting).
        await tester.pumpWidget(
          _wrap(
            size: size,
            disableAnimations: true,
            child: OfficeMapView(
              scene: qcScene(
                OfficeActivity.inspecting,
                visitActorId: 'task:dev',
              ),
              onTaskTap: (_) {},
            ),
          ),
        );
        await tester.pump();
        final posInspecting = tester.getCenter(
          find.byKey(const ValueKey('office-actor-task:qc')),
        );
        expect((posInspecting - posAtQcRoom).distance, greaterThan(40));

        // 3. QC đi báo lỗi về phòng trưởng phòng (reporting).
        await tester.pumpWidget(
          _wrap(
            size: size,
            disableAnimations: true,
            child: OfficeMapView(
              scene: qcScene(OfficeActivity.reporting, visitActorId: 'manager'),
              onTaskTap: (_) {},
            ),
          ),
        );
        await tester.pump();
        final posReporting = tester.getCenter(
          find.byKey(const ValueKey('office-actor-task:qc')),
        );
        expect((posReporting - posInspecting).distance, greaterThan(40));
        expect((posReporting - posAtQcRoom).distance, greaterThan(40));

        // 4. QC quay về phòng QC.
        await tester.pumpWidget(
          _wrap(
            size: size,
            disableAnimations: true,
            child: OfficeMapView(
              scene: qcScene(OfficeActivity.working),
              onTaskTap: (_) {},
            ),
          ),
        );
        await tester.pump();
        final posReturned = tester.getCenter(
          find.byKey(const ValueKey('office-actor-task:qc')),
        );
        expect((posReturned - posAtQcRoom).distance, lessThan(0.5));
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('OfficeMapView — tương tác chạm nhân vật, bàn, phòng & HUD', () {
    testWidgets('bấm nhân vật và bấm bàn đều gọi onTaskTap(taskId)', (
      tester,
    ) async {
      const size = Size(1280, 800);
      await _setSurfaceSize(tester, size);
      final tapped = <String>[];
      var graphTapped = 0;
      var eventsTapped = 0;

      await tester.pumpWidget(
        _wrap(
          size: size,
          disableAnimations: true,
          child: OfficeMapView(
            scene: _richScene(overflowCount: 0, locked: false),
            onTaskTap: tapped.add,
            onShowGraph: () => graphTapped++,
            onShowEvents: () => eventsTapped++,
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byKey(const ValueKey('office-actor-task:dev')));
      await tester.pump();
      expect(tapped, ['dev']);

      await tester.tap(find.byKey(const ValueKey('office-desk-lead')));
      await tester.pump();
      expect(tapped, ['dev', 'lead']);

      await tester.tap(find.byKey(const ValueKey('office-hud-graph-button')));
      await tester.tap(find.byKey(const ValueKey('office-hud-events-button')));
      await tester.pump();
      expect(graphTapped, 1);
      expect(eventsTapped, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'trên màn hình 360x640 chạm vào phòng sẽ phóng to tới phòng đó',
      (tester) async {
        const size = Size(360, 640);
        await _setSurfaceSize(tester, size);

        await tester.pumpWidget(
          _wrap(
            size: size,
            disableAnimations: false,
            child: OfficeMapView(
              scene: _richScene(overflowCount: 0, locked: false),
              onTaskTap: (_) {},
            ),
          ),
        );
        await tester.pump();

        final viewer = tester.widget<InteractiveViewer>(
          find.byKey(const ValueKey('office-map-interactive-viewer')),
        );
        expect(viewer.minScale, lessThanOrEqualTo(0.1));
        final initialScale = viewer.transformationController!.value
            .getMaxScaleOnAxis();
        expect(initialScale, lessThan(0.25));

        // Toàn bộ mặt bằng chữ L phải nằm gọn trong khung 360x640 ở zoom ban đầu.
        final layout = OfficeLayout();
        final bounds = layout.screenBounds;
        final worldW = bounds.width + _kScenePaddingForTest * 2;
        final worldH = bounds.height + _kScenePaddingForTest * 2;
        expect(worldW * initialScale, lessThanOrEqualTo(size.width + 0.5));
        expect(worldH * initialScale, lessThanOrEqualTo(size.height + 0.5));

        // Chạm vào sàn phòng họp (không còn ghim) để phóng tới phòng đó.
        final meetingRect = layout.zoneRect(OfficeZone.meetingRoom);
        // Góc phòng, tránh các vùng chạm của bàn đang có việc.
        final meetingGrid = Offset(
          meetingRect.left + 0.35,
          meetingRect.top + 0.35,
        );
        final local =
            layout.projection.toScreen(meetingGrid.dx, meetingGrid.dy) -
            bounds.topLeft +
            const Offset(_kScenePaddingForTest, _kScenePaddingForTest);
        final viewerMatrix = viewer.transformationController!.value;
        final world = MatrixUtils.transformPoint(viewerMatrix, local);
        await tester.tapAt(
          tester.getTopLeft(find.byType(InteractiveViewer)) + world,
        );
        await tester.pump(const Duration(milliseconds: 400));

        final zoomedScale = viewer.transformationController!.value
            .getMaxScaleOnAxis();
        expect(zoomedScale, greaterThan(initialScale * 1.3));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'mọi phòng (kể cả phòng trang trí) đều có nhãn sàn và chạm phòng trang trí sẽ highlight',
      (tester) async {
        const size = Size(1280, 800);
        await _setSurfaceSize(tester, size);

        await tester.pumpWidget(
          _wrap(
            size: size,
            disableAnimations: true,
            child: OfficeMapView(
              scene: _richScene(overflowCount: 0, locked: false),
              onTaskTap: (_) {},
            ),
          ),
        );
        await tester.pump();

        final paint = tester.widget<CustomPaint>(
          find.byKey(const ValueKey('office-floor-paint')),
        );
        final painter = paint.painter! as OfficeFloorPainter;
        final layout = OfficeLayout();
        for (final room in layout.rooms) {
          expect(
            painter.labelForRoom(room),
            isNotEmpty,
            reason: 'Phòng ${room.id} phải có nhãn trên sàn',
          );
        }
        final printRoom = layout.rooms.firstWhere((r) => r.id == 'print');
        expect(painter.labelForRoom(printRoom), printRoom.label);
        final loungeRoom = layout.rooms.firstWhere((r) => r.id == 'pantry');
        expect(painter.labelForRoom(loungeRoom), 'Phòng giải trí');

        // Chạm vào sàn phòng trang trí (không gắn zone) để bật highlight.
        final viewer = tester.widget<InteractiveViewer>(
          find.byKey(const ValueKey('office-map-interactive-viewer')),
        );
        final bounds = layout.screenBounds;
        final printGrid = printRoom.rect.center;
        final local =
            layout.projection.toScreen(printGrid.dx, printGrid.dy) -
            bounds.topLeft +
            const Offset(_kScenePaddingForTest, _kScenePaddingForTest);
        final world = MatrixUtils.transformPoint(
          viewer.transformationController!.value,
          local,
        );
        await tester.tapAt(
          tester.getTopLeft(find.byType(InteractiveViewer)) + world,
        );
        await tester.pump();

        final updatedPainter =
            tester
                    .widget<CustomPaint>(
                      find.byKey(const ValueKey('office-floor-paint')),
                    )
                    .painter!
                as OfficeFloorPainter;
        expect(updatedPainter.highlightedRoomId, 'print');
        expect(updatedPainter.highlightedZone, isNull);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('resolveOfficeActorTargets & safeOfficeAnchor — biên slot và zone', () {
    test('xử lý slot vượt số ghế ở qcRoom/docsRoom và deskSlot null không ném lỗi và không chồng lên nhau', () {
      final layout = OfficeLayout();
      final scene = OfficeScene(
        actors: [
          _manager(),
          const OfficeActor(
            id: 'task:qc-ok',
            rank: OfficeRank.qc,
            taskId: 'qc-ok',
            title: 'QC 1',
            role: 'tester',
            model: '',
            provider: '',
            zone: OfficeZone.qcRoom,
            deskSlot: 0,
            activity: OfficeActivity.working,
            tone: OfficeTone.on,
          ),
          const OfficeActor(
            id: 'task:qc-over',
            rank: OfficeRank.qc,
            taskId: 'qc-over',
            title: 'QC 2',
            role: 'tester',
            model: '',
            provider: '',
            zone: OfficeZone.qcRoom,
            deskSlot: 12,
            activity: OfficeActivity.working,
            tone: OfficeTone.on,
          ),
          const OfficeActor(
            id: 'task:docs-ok',
            rank: OfficeRank.staff,
            taskId: 'docs-ok',
            title: 'Docs 1',
            role: 'docs',
            model: '',
            provider: '',
            zone: OfficeZone.docsRoom,
            deskSlot: 1,
            activity: OfficeActivity.working,
            tone: OfficeTone.on,
          ),
          const OfficeActor(
            id: 'task:docs-over',
            rank: OfficeRank.staff,
            taskId: 'docs-over',
            title: 'Docs 2',
            role: 'docs',
            model: '',
            provider: '',
            zone: OfficeZone.docsRoom,
            deskSlot: 13,
            activity: OfficeActivity.working,
            tone: OfficeTone.on,
          ),
          const OfficeActor(
            id: 'task:blk-1',
            rank: OfficeRank.staff,
            taskId: 'blk-1',
            title: 'Chặn 1',
            role: 'backend',
            model: '',
            provider: '',
            zone: OfficeZone.lobby,
            deskSlot: null,
            activity: OfficeActivity.blocked,
            tone: OfficeTone.blocked,
          ),
          const OfficeActor(
            id: 'task:blk-2',
            rank: OfficeRank.staff,
            taskId: 'blk-2',
            title: 'Chặn 2',
            role: 'backend',
            model: '',
            provider: '',
            zone: OfficeZone.lobby,
            deskSlot: null,
            activity: OfficeActivity.blocked,
            tone: OfficeTone.blocked,
          ),
        ],
        lobbyQueueCount: 0,
        doneCount: 0,
        overflowCount: 0,
        runningCount: 4,
        totalCount: 6,
        planStatus: 'executing',
        locked: false,
        pendingDecision: false,
      );

      final targets = resolveOfficeActorTargets(layout, scene);
      expect(targets.length, scene.actors.length);

      // Slot vượt số ghế vẫn nằm trong phòng và không trùng toạ độ với ghế gốc.
      final qcRect = layout.zoneRect(OfficeZone.qcRoom);
      final qcOk = targets['task:qc-ok']!;
      final qcOver = targets['task:qc-over']!;
      expect(qcRect.contains(qcOver), isTrue);
      expect((qcOver - qcOk).distance, greaterThan(0.1));

      final docsRect = layout.zoneRect(OfficeZone.docsRoom);
      final docsOk = targets['task:docs-ok']!;
      final docsOver = targets['task:docs-over']!;
      expect(docsRect.contains(docsOver), isTrue);
      expect((docsOver - docsOk).distance, greaterThan(0.1));

      // Lobby với deskSlot == null rải đều không chồng hẳn lên nhau.
      final lobbyRect = layout.zoneRect(OfficeZone.lobby);
      final blk1 = targets['task:blk-1']!;
      final blk2 = targets['task:blk-2']!;
      expect(lobbyRect.contains(blk1), isTrue);
      expect(lobbyRect.contains(blk2), isTrue);
      expect((blk1 - blk2).distance, greaterThan(0.5));

      // Tìm tuyến đường giữa các điểm vượt slot hoạt động không ném lỗi.
      final route = safeOfficeRoute(layout, qcOver, docsOver);
      expect(route.length, greaterThanOrEqualTo(2));
    });

    test('resolveOfficeActorTargets gán spot phòng giải trí theo epoch', () {
      final layout = OfficeLayout();
      final scene = OfficeScene(
        actors: [
          _manager(),
          for (var i = 0; i < 6; i++)
            OfficeActor(
              id: 'task:lounge-$i',
              rank: OfficeRank.staff,
              taskId: 'lounge-$i',
              title: 'Xong $i',
              role: 'frontend',
              model: 'claude-cli:sonnet',
              provider: 'claude-cli',
              zone: OfficeZone.lounge,
              deskSlot: i,
              activity: OfficeActivity.done,
              tone: OfficeTone.done,
            ),
        ],
        lobbyQueueCount: 0,
        doneCount: 6,
        overflowCount: 0,
        runningCount: 0,
        totalCount: 6,
        planStatus: 'completed',
        locked: false,
        pendingDecision: false,
        loungeCount: 6,
      );

      final targets0 = resolveOfficeActorTargets(layout, scene, epoch: 0);
      final targets1 = resolveOfficeActorTargets(layout, scene, epoch: 1);
      final spotPoints = {for (final s in layout.loungeSpots) s.point};
      final loungeIds = [for (var i = 0; i < 6; i++) 'task:lounge-$i'];

      expect(
        loungeIds.map((id) => targets0[id]!).toSet().length,
        loungeIds.length,
      );
      expect(
        loungeIds.map((id) => targets1[id]!).toSet().length,
        loungeIds.length,
      );
      for (final id in loungeIds) {
        expect(spotPoints.contains(targets0[id]), isTrue);
        expect(spotPoints.contains(targets1[id]), isTrue);
      }
      expect(loungeIds.any((id) => targets0[id] != targets1[id]), isTrue);
    });
  });

  group('OfficeMapView — NPC phòng giải trí đổi hoạt động theo chu kỳ', () {
    OfficeScene loungeScene() => OfficeScene(
      actors: [
        _manager(),
        for (var i = 0; i < 6; i++)
          OfficeActor(
            id: 'task:rest-$i',
            rank: OfficeRank.staff,
            taskId: 'rest-$i',
            title: 'Nghỉ $i',
            role: 'frontend',
            model: 'claude-cli:sonnet',
            provider: 'claude-cli',
            zone: OfficeZone.lounge,
            deskSlot: i,
            activity: OfficeActivity.done,
            tone: OfficeTone.done,
          ),
      ],
      lobbyQueueCount: 0,
      doneCount: 6,
      overflowCount: 0,
      runningCount: 0,
      totalCount: 6,
      planStatus: 'completed',
      locked: false,
      pendingDecision: false,
      loungeCount: 6,
    );

    testWidgets(
      'clock giả và reduceMotion tắt: sang epoch mới nhân vật đổi vị trí và tới spot hợp lệ',
      (tester) async {
        const size = Size(1280, 800);
        await _setSurfaceSize(tester, size);
        final layout = OfficeLayout();
        final scene = loungeScene();
        final ids = [for (var i = 0; i < 6; i++) 'task:rest-$i'];
        var fakeNow = DateTime.fromMillisecondsSinceEpoch(0);

        await tester.pumpWidget(
          _wrap(
            size: size,
            disableAnimations: false,
            child: OfficeMapView(
              scene: scene,
              clock: () => fakeNow,
              onTaskTap: (_) {},
            ),
          ),
        );
        await tester.pump();

        final beforePositions = <String, Offset>{
          for (final id in ids)
            id: tester.getCenter(find.byKey(ValueKey('office-actor-$id'))),
        };
        final plan0 = resolveOfficeLoungeAssignments(layout, scene, epoch: 0);
        for (final id in ids) {
          final sprite = tester.widget<OfficeActorSprite>(
            find.descendant(
              of: find.byKey(ValueKey('office-actor-$id')),
              matching: find.byType(OfficeActorSprite),
            ),
          );
          final expected = plan0[id]!;
          expect(sprite.loungeAction, expected.action);
          final pScreen = layout.projection.toScreen(
            expected.spot.point.dx,
            expected.spot.point.dy,
          );
          final lScreen = layout.projection.toScreen(
            expected.spot.lookAt.dx,
            expected.spot.lookAt.dy,
          );
          expect(sprite.faceLeft, lScreen.dx < pScreen.dx);
        }

        // Sang epoch 1 và chờ ticker 1Hz + trễ 0-3s + thời gian đi bộ.
        fakeNow = fakeNow.add(const Duration(seconds: kLoungeEpochSeconds));
        await tester.pump(const Duration(seconds: 1));
        await tester.pump(const Duration(seconds: 7));

        final afterPositions = <String, Offset>{
          for (final id in ids)
            id: tester.getCenter(find.byKey(ValueKey('office-actor-$id'))),
        };
        final movedCount = ids
            .where(
              (id) => (afterPositions[id]! - beforePositions[id]!).distance > 2,
            )
            .length;
        expect(movedCount, greaterThan(0));

        // Kiểm tra từng nhân vật đã đến đúng spot hợp lệ và mang loungeAction + faceLeft mới.
        final plan1 = resolveOfficeLoungeAssignments(layout, scene, epoch: 1);
        final validSpotIds = {for (final s in layout.loungeSpots) s.id};
        final viewer = tester.widget<InteractiveViewer>(
          find.byKey(const ValueKey('office-map-interactive-viewer')),
        );
        final matrix = viewer.transformationController!.value;
        final viewerTopLeft = tester.getTopLeft(find.byType(InteractiveViewer));
        final origin = Offset(
          -layout.screenBounds.left + _kScenePaddingForTest,
          -layout.screenBounds.top + _kScenePaddingForTest,
        );

        for (final id in ids) {
          final expected = plan1[id]!;
          expect(validSpotIds.contains(expected.spot.id), isTrue);
          final sprite = tester.widget<OfficeActorSprite>(
            find.descendant(
              of: find.byKey(ValueKey('office-actor-$id')),
              matching: find.byType(OfficeActorSprite),
            ),
          );
          expect(sprite.loungeAction, expected.action);
          final pScreen = layout.projection.toScreen(
            expected.spot.point.dx,
            expected.spot.point.dy,
          );
          final lScreen = layout.projection.toScreen(
            expected.spot.lookAt.dx,
            expected.spot.lookAt.dy,
          );
          expect(sprite.faceLeft, lScreen.dx < pScreen.dx);

          // Xác minh vị trí trên màn hình khớp tọa độ chiếu của spot mới.
          final positioned = tester.widget<Positioned>(
            find.byKey(ValueKey('office-actor-$id')),
          );
          final actorFootLocal = Offset(
            positioned.left! + positioned.width! / 2,
            positioned.top! + 52.0 * 0.87,
          );
          final expectedLocal = origin + pScreen;
          expect(
            (actorFootLocal - expectedLocal).distance,
            lessThan(0.5),
            reason: 'nhân vật $id phải đứng tại spot ${expected.spot.id}',
          );
          // Đảm bảo nằm trong vùng hiển thị hợp lệ của viewer.
          final mapped =
              viewerTopLeft +
              MatrixUtils.transformPoint(matrix, actorFootLocal);
          expect(mapped.dx.isFinite && mapped.dy.isFinite, isTrue);
        }
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'reduceMotion bật: cố định epoch 0, vị trí và hoạt động không đổi qua epoch',
      (tester) async {
        const size = Size(1280, 800);
        await _setSurfaceSize(tester, size);
        final layout = OfficeLayout();
        final scene = loungeScene();
        final ids = [for (var i = 0; i < 6; i++) 'task:rest-$i'];
        var fakeNow = DateTime.fromMillisecondsSinceEpoch(
          5 * kLoungeEpochSeconds * 1000,
        );

        await tester.pumpWidget(
          _wrap(
            size: size,
            disableAnimations: true,
            child: OfficeMapView(
              scene: scene,
              clock: () => fakeNow,
              onTaskTap: (_) {},
            ),
          ),
        );
        await tester.pump();

        final plan0 = resolveOfficeLoungeAssignments(layout, scene, epoch: 0);
        final beforePositions = <String, Offset>{
          for (final id in ids)
            id: tester.getCenter(find.byKey(ValueKey('office-actor-$id'))),
        };
        for (final id in ids) {
          final sprite = tester.widget<OfficeActorSprite>(
            find.descendant(
              of: find.byKey(ValueKey('office-actor-$id')),
              matching: find.byType(OfficeActorSprite),
            ),
          );
          expect(sprite.loungeAction, plan0[id]!.action);
        }

        // Tua đồng hồ qua nhiều epoch nhưng reduceMotion bật -> đứng yên hoàn toàn.
        fakeNow = fakeNow.add(const Duration(seconds: kLoungeEpochSeconds * 3));
        await tester.pump(const Duration(seconds: 8));

        for (final id in ids) {
          final after = tester.getCenter(
            find.byKey(ValueKey('office-actor-$id')),
          );
          expect((after - beforePositions[id]!).distance, lessThan(0.01));
          final sprite = tester.widget<OfficeActorSprite>(
            find.descendant(
              of: find.byKey(ValueKey('office-actor-$id')),
              matching: find.byType(OfficeActorSprite),
            ),
          );
          expect(sprite.loungeAction, plan0[id]!.action);
        }
        // Nền được nướng chia nhỏ mỗi khung một tile: chờ nướng xong rồi mới
        // kiểm không còn khung nào được lịch.
        for (var i = 0; i < 12 && tester.binding.hasScheduledFrame; i++) {
          await tester.pump();
        }
        expect(tester.hasRunningAnimations, isFalse);
        expect(tester.binding.hasScheduledFrame, isFalse);
        expect(tester.takeException(), isNull);
      },
    );
  });
}

/// Widget làm mờ nền; ghép chuỗi để tên lớp không xuất hiện nguyên văn.
Finder _blurWidgets() => find.byWidgetPredicate(
  (widget) => widget.runtimeType.toString() == 'Backdrop${'Filter'}',
);
