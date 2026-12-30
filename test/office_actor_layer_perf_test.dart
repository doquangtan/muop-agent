import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/presentation/office_actor_layer.dart';
import 'package:muop_agent/features/office_map/presentation/office_actor_sprite.dart';
import 'package:muop_agent/features/office_map/presentation/office_layout.dart';

const double _kScenePadding = 76.0;

Size _worldSizeOf(OfficeLayout layout) => Size(
  (layout.screenBounds.width + _kScenePadding * 2).ceilToDouble(),
  (layout.screenBounds.height + _kScenePadding * 2).ceilToDouble(),
);

Offset _originOf(OfficeLayout layout) => Offset(
  -layout.screenBounds.left + _kScenePadding,
  -layout.screenBounds.top + _kScenePadding,
);

int _countLayers(Layer? root) {
  if (root == null) return 0;
  var count = 1;
  if (root is ContainerLayer) {
    var child = root.firstChild;
    while (child != null) {
      count += _countLayers(child);
      child = child.nextSibling;
    }
  }
  return count;
}

bool _containsLayer(Layer? root, Layer target) {
  if (root == null) return false;
  if (identical(root, target)) return true;
  if (root is ContainerLayer) {
    var child = root.firstChild;
    while (child != null) {
      if (_containsLayer(child, target)) return true;
      child = child.nextSibling;
    }
  }
  return false;
}

OfficeScene _buildSeventeenActorScene() {
  final actors = <OfficeActor>[
    const OfficeActor(
      id: 'manager',
      rank: OfficeRank.manager,
      taskId: '',
      title: 'Trưởng phòng',
      role: 'coordinator',
      model: 'claude-cli:claude-sonnet-5-5-high',
      provider: 'claude-cli',
      zone: OfficeZone.managerRoom,
      activity: OfficeActivity.idle,
      tone: OfficeTone.off,
    ),
    for (var i = 0; i < 8; i++)
      OfficeActor(
        id: 'task:work-$i',
        rank: i == 0 ? OfficeRank.leader : OfficeRank.staff,
        taskId: 'work-$i',
        title: 'Việc chạy $i',
        role: 'frontend',
        model: i.isEven
            ? 'claude-cli:claude-sonnet-5-5-high'
            : 'agy:gemini-4-neon-high',
        provider: i.isEven ? 'claude-cli' : 'agy',
        zone: OfficeZone.codingFloor,
        deskSlot: i,
        activity: OfficeActivity.working,
        tone: OfficeTone.on,
        action: 'Đang sửa tệp $i…',
      ),
    for (var i = 0; i < 8; i++)
      OfficeActor(
        id: 'task:lounge-$i',
        rank: OfficeRank.staff,
        taskId: 'lounge-$i',
        title: 'Việc xong $i',
        role: 'backend',
        model: 'codex:gpt-5-codex-medium',
        provider: 'codex',
        zone: OfficeZone.lounge,
        deskSlot: i,
        activity: OfficeActivity.done,
        tone: OfficeTone.done,
      ),
  ];

  return OfficeScene(
    actors: actors,
    lobbyQueueCount: 0,
    doneCount: 8,
    overflowCount: 0,
    runningCount: 8,
    totalCount: 16,
    planStatus: 'executing',
    locked: false,
    pendingDecision: false,
    loungeCount: 8,
  );
}

OfficeScene _buildStaticOnlyScene() {
  return const OfficeScene(
    actors: [
      OfficeActor(
        id: 'manager',
        rank: OfficeRank.manager,
        taskId: '',
        title: 'Trưởng phòng',
        role: 'coordinator',
        model: 'claude-cli:claude-sonnet-5-5',
        provider: 'claude-cli',
        zone: OfficeZone.managerRoom,
        activity: OfficeActivity.waiting,
        tone: OfficeTone.off,
      ),
      OfficeActor(
        id: 'task:blocked-1',
        rank: OfficeRank.staff,
        taskId: 'blocked-1',
        title: 'Việc bị chặn',
        role: 'backend',
        model: 'agy:gemini-4-neon',
        provider: 'agy',
        zone: OfficeZone.lobby,
        deskSlot: 0,
        activity: OfficeActivity.blocked,
        tone: OfficeTone.blocked,
      ),
      OfficeActor(
        id: 'task:review-1',
        rank: OfficeRank.staff,
        taskId: 'review-1',
        title: 'Chờ duyệt',
        role: 'frontend',
        model: 'claude-cli:claude-sonnet-5-5',
        provider: 'claude-cli',
        zone: OfficeZone.codingFloor,
        deskSlot: 1,
        activity: OfficeActivity.awaitingReview,
        tone: OfficeTone.on,
      ),
      OfficeActor(
        id: 'task:failed-1',
        rank: OfficeRank.staff,
        taskId: 'failed-1',
        title: 'Việc lỗi',
        role: 'frontend',
        model: 'codex:gpt-5-codex',
        provider: 'codex',
        zone: OfficeZone.codingFloor,
        deskSlot: 2,
        activity: OfficeActivity.failed,
        tone: OfficeTone.failed,
      ),
    ],
    lobbyQueueCount: 1,
    doneCount: 0,
    overflowCount: 0,
    runningCount: 0,
    totalCount: 3,
    planStatus: 'executing',
    locked: false,
    pendingDecision: false,
  );
}

Widget _wrapBare({
  required Widget child,
  required Size size,
  bool disableAnimations = false,
  bool tickerEnabled = true,
  Brightness brightness = Brightness.dark,
}) {
  final theme = buildAppTheme(
    seedColor: kDefaultThemeSeed,
    brightness: brightness,
  );
  return Directionality(
    textDirection: TextDirection.ltr,
    child: MediaQuery(
      data: MediaQueryData(size: size, disableAnimations: disableAnimations),
      child: Theme(
        data: theme,
        child: TickerMode(
          enabled: tickerEnabled,
          child: SizedBox(width: size.width, height: size.height, child: child),
        ),
      ),
    ),
  );
}

Widget _wrapApp({
  required Widget child,
  required Size size,
  bool disableAnimations = false,
  Brightness brightness = Brightness.dark,
}) {
  return MaterialApp(
    theme: buildAppTheme(seedColor: kDefaultThemeSeed, brightness: brightness),
    home: MediaQuery(
      data: MediaQueryData(size: size, disableAnimations: disableAnimations),
      child: Scaffold(
        body: SizedBox(width: size.width, height: size.height, child: child),
      ),
    ),
  );
}

void _configureSurface(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

void main() {
  group('OfficeActorLayer — tối ưu lớp compositor và đồng hồ chung', () {
    testWidgets(
      '17 nhân vật chỉ dùng 1 RepaintBoundary và <= 8 lớp compositor (giảm rõ so với boundary riêng)',
      (tester) async {
        final layout = OfficeLayout();
        final worldSize = _worldSizeOf(layout);
        final origin = _originOf(layout);
        final scene = _buildSeventeenActorScene();
        expect(scene.actors, hasLength(17));
        _configureSurface(tester, worldSize);

        await tester.pumpWidget(
          _wrapBare(
            size: worldSize,
            disableAnimations: true,
            child: OfficeActorLayer(
              layout: layout,
              origin: origin,
              scene: scene,
              clock: () => DateTime.fromMillisecondsSinceEpoch(0),
            ),
          ),
        );
        await tester.pump();

        final layerFinder = find.byType(OfficeActorLayer);
        final boundaries = find.descendant(
          of: layerFinder,
          matching: find.byType(RepaintBoundary),
        );
        expect(boundaries, findsOneWidget);
        expect(boundaries.evaluate().length, lessThanOrEqualTo(2));

        // Không tạo thêm lớp compositor từ Opacity / ClipRRect / ShaderMask.
        expect(
          find.descendant(of: layerFinder, matching: find.byType(Opacity)),
          findsNothing,
        );
        expect(
          find.descendant(of: layerFinder, matching: find.byType(ClipRRect)),
          findsNothing,
        );
        expect(
          find.descendant(of: layerFinder, matching: find.byType(ShaderMask)),
          findsNothing,
        );

        // Kiểm duyệt debugLayer từ RenderView và nhánh của OfficeActorLayer.
        final rootLayer = tester.binding.renderViews.first.debugLayer;
        expect(rootLayer, isNotNull);

        final boundaryRo = tester.renderObject<RenderRepaintBoundary>(
          boundaries,
        );
        final actorSubtreeLayer = boundaryRo.debugLayer;
        expect(actorSubtreeLayer, isNotNull);
        expect(_containsLayer(rootLayer, actorSubtreeLayer!), isTrue);

        final actorLayerCount = _countLayers(actorSubtreeLayer);
        final optimizedRenderViewLayerCount = _countLayers(rootLayer);
        expect(actorLayerCount, greaterThanOrEqualTo(1));
        expect(actorLayerCount, lessThanOrEqualTo(8));
        expect(optimizedRenderViewLayerCount, lessThanOrEqualTo(8));

        // Đối chiếu với cách cũ (mỗi sprite 1 RepaintBoundary riêng) trên cùng 17 nhân vật.
        await tester.pumpWidget(
          _wrapBare(
            size: worldSize,
            disableAnimations: true,
            child: Stack(
              children: [
                for (var i = 0; i < scene.actors.length; i++)
                  Positioned(
                    left: (i % 6) * 60.0,
                    top: (i ~/ 6) * 60.0,
                    child: OfficeActorSprite(
                      actor: scene.actors[i],
                      ownRepaintBoundary: true,
                    ),
                  ),
              ],
            ),
          ),
        );
        await tester.pump();

        final legacyLayerCount = _countLayers(
          tester.binding.renderViews.first.debugLayer,
        );
        expect(legacyLayerCount, greaterThanOrEqualTo(34));
        expect(optimizedRenderViewLayerCount, lessThan(legacyLayerCount ~/ 3));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '17 sprite trong OfficeActorLayer dùng chung 1 đồng hồ và không tạo ticker riêng',
      (tester) async {
        final layout = OfficeLayout();
        final worldSize = _worldSizeOf(layout);
        final origin = _originOf(layout);
        final scene = _buildSeventeenActorScene();
        _configureSurface(tester, worldSize);

        await tester.pumpWidget(
          _wrapBare(
            size: worldSize,
            disableAnimations: false,
            child: OfficeActorLayer(
              layout: layout,
              origin: origin,
              scene: scene,
              clock: () => DateTime.fromMillisecondsSinceEpoch(0),
            ),
          ),
        );

        final layerState = tester.state<State<OfficeActorLayer>>(
          find.byType(OfficeActorLayer),
        );
        final sharedClock = OfficeActorLayer.debugSharedClockMs(layerState);
        final states = OfficeActorLayer.debugTickerStates(layerState);
        expect(states.sprite, isTrue);
        expect(states.walk, isFalse);
        expect(states.epoch, isTrue);

        final spriteFinder = find.byType(OfficeActorSprite);
        expect(spriteFinder, findsNWidgets(17));
        for (var i = 0; i < 17; i++) {
          final itemFinder = spriteFinder.at(i);
          final spriteWidget = tester.widget<OfficeActorSprite>(itemFinder);
          expect(spriteWidget.ownRepaintBoundary, isFalse);
          expect(identical(spriteWidget.sharedClockMs, sharedClock), isTrue);

          final spriteState = tester.state<State<OfficeActorSprite>>(
            itemFinder,
          );
          expect(OfficeActorSprite.debugHasOwnTicker(spriteState), isFalse);
          expect(
            OfficeActorSprite.debugIsOwnTickerRunning(spriteState),
            isFalse,
          );
        }

        expect(sharedClock.value, 0);
        await tester.pump(const Duration(milliseconds: 250));
        expect(sharedClock.value, greaterThan(0));

        // Kiểm tra pha đổi ở cả 3 nhóm: trưởng phòng idle, worker working và lounge.
        for (final id in const ['manager', 'task:work-0', 'task:lounge-0']) {
          final paint = tester.widget<CustomPaint>(
            find.byKey(ValueKey('office-actor-paint-$id')),
          );
          final painter = paint.painter! as OfficeActorSpritePainter;
          expect(
            painter.phase.value,
            greaterThan(0.0),
            reason: 'Nhân vật $id phải nhận pha > 0 từ đồng hồ chung',
          );
        }
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'OfficeActorSprite với sharedClockMs đổi pha ngay theo đồng hồ ngoài mà không có timer riêng; sharedClockMs == null giữ hành vi cũ',
      (tester) async {
        const size = Size(300, 300);
        _configureSurface(tester, size);

        const workingActor = OfficeActor(
          id: 'shared-worker',
          rank: OfficeRank.staff,
          taskId: 'w1',
          title: 'Worker',
          role: 'frontend',
          model: 'claude-cli:sonnet',
          provider: 'claude-cli',
          zone: OfficeZone.codingFloor,
          deskSlot: 0,
          activity: OfficeActivity.working,
          tone: OfficeTone.on,
        );
        const loungeActor = OfficeActor(
          id: 'shared-lounge',
          rank: OfficeRank.staff,
          taskId: 'l1',
          title: 'Lounge',
          role: 'backend',
          model: 'agy:gemini',
          provider: 'agy',
          zone: OfficeZone.lounge,
          activity: OfficeActivity.done,
          tone: OfficeTone.done,
        );

        final externalClock = ValueNotifier<int>(0);
        addTearDown(externalClock.dispose);

        await tester.pumpWidget(
          _wrapBare(
            size: size,
            disableAnimations: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                OfficeActorSprite(
                  actor: workingActor,
                  ownRepaintBoundary: false,
                  sharedClockMs: externalClock,
                ),
                OfficeActorSprite(
                  actor: loungeActor,
                  loungeAction: OfficeLoungeAction.chat,
                  ownRepaintBoundary: false,
                  sharedClockMs: externalClock,
                ),
              ],
            ),
          ),
        );

        final workerState = tester.state<State<OfficeActorSprite>>(
          find.byType(OfficeActorSprite).first,
        );
        expect(OfficeActorSprite.debugHasOwnTicker(workerState), isFalse);
        expect(OfficeActorSprite.debugIsOwnTickerRunning(workerState), isFalse);
        expect(
          find.descendant(
            of: find.byType(OfficeActorSprite),
            matching: find.byType(RepaintBoundary),
          ),
          findsNothing,
        );

        final workerPainter =
            tester
                    .widget<CustomPaint>(
                      find.byKey(
                        const ValueKey('office-actor-paint-shared-worker'),
                      ),
                    )
                    .painter!
                as OfficeActorSpritePainter;
        final loungePainter =
            tester
                    .widget<CustomPaint>(
                      find.byKey(
                        const ValueKey('office-actor-paint-shared-lounge'),
                      ),
                    )
                    .painter!
                as OfficeActorSpritePainter;

        // Không advance externalClock thì pump bao lâu pha vẫn bằng 0 (không có timer riêng).
        await tester.pump(const Duration(milliseconds: 500));
        expect(workerPainter.phase.value, 0.0);
        expect(loungePainter.phase.value, 0.0);

        // Advance đồng hồ chung: pha đổi ngay lập tức mà không cần pump timer.
        externalClock.value = 150;
        expect(workerPainter.phase.value, closeTo(150 / 600, 1e-9));
        expect(loungePainter.phase.value, closeTo(150 / 1200, 1e-9));

        externalClock.value = 750;
        expect(workerPainter.phase.value, closeTo(150 / 600, 1e-9));
        expect(loungePainter.phase.value, closeTo(750 / 1200, 1e-9));

        // Khi bật reduceMotion, pha dừng về 0 dù đồng hồ chung tiếp tục chạy.
        await tester.pumpWidget(
          _wrapBare(
            size: size,
            disableAnimations: true,
            child: OfficeActorSprite(
              actor: workingActor,
              ownRepaintBoundary: false,
              sharedClockMs: externalClock,
            ),
          ),
        );
        final reducedPainter =
            tester
                    .widget<CustomPaint>(
                      find.byKey(
                        const ValueKey('office-actor-paint-shared-worker'),
                      ),
                    )
                    .painter!
                as OfficeActorSpritePainter;
        expect(reducedPainter.phase.value, 0.0);
        externalClock.value = 1050;
        expect(reducedPainter.phase.value, 0.0);

        // Khi sharedClockMs == null: giữ nguyên hành vi cũ (tự có ticker và RepaintBoundary).
        await tester.pumpWidget(
          _wrapBare(
            size: size,
            disableAnimations: false,
            child: const OfficeActorSprite(actor: workingActor, fps: 10),
          ),
        );
        final standaloneState = tester.state<State<OfficeActorSprite>>(
          find.byType(OfficeActorSprite),
        );
        expect(OfficeActorSprite.debugHasOwnTicker(standaloneState), isTrue);
        expect(
          OfficeActorSprite.debugIsOwnTickerRunning(standaloneState),
          isTrue,
        );
        expect(
          find.descendant(
            of: find.byType(OfficeActorSprite),
            matching: find.byType(RepaintBoundary),
          ),
          findsOneWidget,
        );
        final standalonePainter =
            tester
                    .widget<CustomPaint>(
                      find.byKey(
                        const ValueKey('office-actor-paint-shared-worker'),
                      ),
                    )
                    .painter!
                as OfficeActorSpritePainter;
        await tester.pump(const Duration(milliseconds: 300));
        expect(standalonePainter.phase.value, greaterThan(0.0));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'khi không có nhân vật cần animation lặp thì ticker chung dừng; bật lại khi có nhân vật làm việc',
      (tester) async {
        final layout = OfficeLayout();
        final worldSize = _worldSizeOf(layout);
        final origin = _originOf(layout);
        final staticScene = _buildStaticOnlyScene();
        _configureSurface(tester, worldSize);

        await tester.pumpWidget(
          _wrapBare(
            size: worldSize,
            disableAnimations: false,
            child: OfficeActorLayer(
              layout: layout,
              origin: origin,
              scene: staticScene,
              clock: () => DateTime.fromMillisecondsSinceEpoch(0),
            ),
          ),
        );

        final layerState = tester.state<State<OfficeActorLayer>>(
          find.byType(OfficeActorLayer),
        );
        final sharedClock = OfficeActorLayer.debugSharedClockMs(layerState);
        final initialStates = OfficeActorLayer.debugTickerStates(layerState);
        expect(initialStates.sprite, isFalse);
        expect(initialStates.walk, isFalse);
        expect(initialStates.epoch, isFalse);

        await tester.pump(const Duration(seconds: 2));
        expect(sharedClock.value, 0);
        expect(tester.hasRunningAnimations, isFalse);
        expect(tester.binding.hasScheduledFrame, isFalse);

        // Chuyển sang cảnh có nhân vật đang làm việc -> ticker chung chạy.
        final workingScene = _buildSeventeenActorScene();
        await tester.pumpWidget(
          _wrapBare(
            size: worldSize,
            disableAnimations: false,
            child: OfficeActorLayer(
              layout: layout,
              origin: origin,
              scene: workingScene,
              clock: () => DateTime.fromMillisecondsSinceEpoch(0),
            ),
          ),
        );
        expect(OfficeActorLayer.debugTickerStates(layerState).sprite, isTrue);
        await tester.pump(const Duration(milliseconds: 250));
        expect(sharedClock.value, greaterThan(0));

        // Quay lại cảnh toàn trạng thái tĩnh và đợi đi bộ xong -> toàn bộ ticker dừng hẳn.
        await tester.pumpWidget(
          _wrapBare(
            size: worldSize,
            disableAnimations: false,
            child: OfficeActorLayer(
              layout: layout,
              origin: origin,
              scene: staticScene,
              clock: () => DateTime.fromMillisecondsSinceEpoch(0),
            ),
          ),
        );
        await tester.pump(const Duration(seconds: 4));

        final settledStates = OfficeActorLayer.debugTickerStates(layerState);
        expect(settledStates.walk, isFalse);
        expect(settledStates.epoch, isFalse);
        expect(settledStates.sprite, isFalse);

        final clockAtStop = sharedClock.value;
        await tester.pump(const Duration(seconds: 1));
        expect(sharedClock.value, clockAtStop);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'reduceMotion bật: dừng mọi ticker và mọi sprite đứng yên ở pha 0',
      (tester) async {
        final layout = OfficeLayout();
        final worldSize = _worldSizeOf(layout);
        final origin = _originOf(layout);
        final scene = _buildSeventeenActorScene();
        _configureSurface(tester, worldSize);

        await tester.pumpWidget(
          _wrapBare(
            size: worldSize,
            disableAnimations: true,
            child: OfficeActorLayer(
              layout: layout,
              origin: origin,
              scene: scene,
              clock: () => DateTime.fromMillisecondsSinceEpoch(0),
            ),
          ),
        );
        await tester.pump(const Duration(seconds: 2));

        final layerState = tester.state<State<OfficeActorLayer>>(
          find.byType(OfficeActorLayer),
        );
        final sharedClock = OfficeActorLayer.debugSharedClockMs(layerState);
        final states = OfficeActorLayer.debugTickerStates(layerState);
        expect(states.walk, isFalse);
        expect(states.epoch, isFalse);
        expect(states.sprite, isFalse);
        expect(sharedClock.value, 0);

        for (final actor in scene.actors) {
          final paint = tester.widget<CustomPaint>(
            find.byKey(ValueKey('office-actor-paint-${actor.id}')),
          );
          final painter = paint.painter! as OfficeActorSpritePainter;
          expect(painter.phase.value, 0.0);
        }

        expect(tester.hasRunningAnimations, isFalse);
        expect(tester.binding.hasScheduledFrame, isFalse);

        // Chuyển động bình thường rồi bật reduceMotion giữa chừng -> ticker dừng, pha về 0.
        await tester.pumpWidget(
          _wrapBare(
            size: worldSize,
            disableAnimations: false,
            child: OfficeActorLayer(
              layout: layout,
              origin: origin,
              scene: scene,
              clock: () => DateTime.fromMillisecondsSinceEpoch(0),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 250));
        expect(sharedClock.value, greaterThan(0));

        await tester.pumpWidget(
          _wrapBare(
            size: worldSize,
            disableAnimations: true,
            child: OfficeActorLayer(
              layout: layout,
              origin: origin,
              scene: scene,
              clock: () => DateTime.fromMillisecondsSinceEpoch(0),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 500));
        final stoppedStates = OfficeActorLayer.debugTickerStates(layerState);
        expect(stoppedStates.walk, isFalse);
        expect(stoppedStates.epoch, isFalse);
        expect(stoppedStates.sprite, isFalse);
        expect(sharedClock.value, 0);
        for (final actor in scene.actors) {
          final paint = tester.widget<CustomPaint>(
            find.byKey(ValueKey('office-actor-paint-${actor.id}')),
          );
          final painter = paint.painter! as OfficeActorSpritePainter;
          expect(painter.phase.value, 0.0);
        }
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('hỗ trợ tham số tùy chọn spriteFps và walkFps', (tester) async {
      final layout = OfficeLayout();
      final worldSize = _worldSizeOf(layout);
      final origin = _originOf(layout);
      final scene = _buildSeventeenActorScene();
      _configureSurface(tester, worldSize);

      // Mặc định walkFps dùng fps (24).
      final defaultLayer = OfficeActorLayer(
        layout: layout,
        origin: origin,
        scene: scene,
      );
      expect(defaultLayer.effectiveWalkFps, 24);
      expect(defaultLayer.spriteFps, 12);

      await tester.pumpWidget(
        _wrapBare(
          size: worldSize,
          disableAnimations: false,
          child: OfficeActorLayer(
            layout: layout,
            origin: origin,
            scene: scene,
            walkFps: 10,
            spriteFps: 4,
            clock: () => DateTime.fromMillisecondsSinceEpoch(0),
          ),
        ),
      );

      final layerWidget = tester.widget<OfficeActorLayer>(
        find.byType(OfficeActorLayer),
      );
      expect(layerWidget.effectiveWalkFps, 10);
      expect(layerWidget.spriteFps, 4);

      final layerState = tester.state<State<OfficeActorLayer>>(
        find.byType(OfficeActorLayer),
      );
      final sharedClock = OfficeActorLayer.debugSharedClockMs(layerState);

      // Ở 4 fps (chu kỳ 250ms): sau 100ms chưa tick, sau thêm 200ms (tổng 300ms) tick đúng 1 lần.
      await tester.pump(const Duration(milliseconds: 100));
      expect(sharedClock.value, 0);
      await tester.pump(const Duration(milliseconds: 200));
      expect(sharedClock.value, 250);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'key widget, nhãn trợ năng và hành vi chạm giữ nguyên với 17 nhân vật',
      (tester) async {
        final handle = tester.ensureSemantics();
        final layout = OfficeLayout();
        final worldSize = _worldSizeOf(layout);
        final origin = _originOf(layout);
        final scene = _buildSeventeenActorScene();
        _configureSurface(tester, worldSize);

        final tappedTaskIds = <String>[];
        await tester.pumpWidget(
          _wrapApp(
            size: worldSize,
            disableAnimations: true,
            child: OfficeActorLayer(
              layout: layout,
              origin: origin,
              scene: scene,
              clock: () => DateTime.fromMillisecondsSinceEpoch(0),
              onTaskTap: tappedTaskIds.add,
            ),
          ),
        );
        await tester.pump();

        // Đủ 17 key nhân vật, 17 key CustomPaint và 8 bong bóng hành động.
        for (final actor in scene.actors) {
          expect(
            find.byKey(ValueKey('office-actor-${actor.id}')),
            findsOneWidget,
          );
          expect(
            find.byKey(ValueKey('office-actor-paint-${actor.id}')),
            findsOneWidget,
          );
        }
        for (var i = 0; i < 8; i++) {
          expect(
            find.byKey(ValueKey('office-actor-action-task:work-$i')),
            findsOneWidget,
          );
        }

        // Kiểm nhãn trợ năng tiếng Việt.
        expect(
          find.bySemanticsLabel(RegExp('Cấp cao, Việc chạy 0.*Đang làm việc')),
          findsOneWidget,
        );
        expect(
          find.bySemanticsLabel(RegExp('Trưởng phòng.*claude-cli')),
          findsOneWidget,
        );

        // Chạm vào nhân vật có taskId kích hoạt onTaskTap đúng taskId.
        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('office-actor-task:work-0')),
            matching: find.byType(OfficeActorSprite),
          ),
        );
        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('office-actor-task:work-7')),
            matching: find.byType(OfficeActorSprite),
          ),
        );
        // Chạm vào trưởng phòng (taskId rỗng) không gọi onTaskTap.
        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('office-actor-manager')),
            matching: find.byType(OfficeActorSprite),
          ),
        );
        await tester.pump();

        expect(tappedTaskIds, equals(['work-0', 'work-7']));
        expect(tester.takeException(), isNull);
        handle.dispose();
      },
    );
  });
}
