import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/perf/frame_governor.dart';
import 'package:muop_agent/core/perf/perf_runtime.dart';
import 'package:muop_agent/core/storage/local_config_store.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/presentation/office_actor_layer.dart';
import 'package:muop_agent/features/office_map/presentation/office_actor_sprite.dart';
import 'package:muop_agent/features/office_map/presentation/office_floor_painter.dart';
import 'package:muop_agent/features/office_map/presentation/office_map_view.dart';
import 'package:muop_agent/features/office_map/presentation/office_world_bake.dart';

OfficeScene _buildMixedScene({
  OfficeZone walkerZone = OfficeZone.codingFloor,
  OfficeActivity walkerActivity = OfficeActivity.working,
  bool locked = false,
  int overflowCount = 0,
}) {
  return OfficeScene(
    actors: [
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
      const OfficeActor(
        id: 'task:work-1',
        rank: OfficeRank.staff,
        taskId: 'work-1',
        title: 'Xây giao diện',
        role: 'frontend',
        model: 'claude-cli:claude-sonnet-5-5-high',
        provider: 'claude-cli',
        zone: OfficeZone.codingFloor,
        deskSlot: 0,
        activity: OfficeActivity.working,
        tone: OfficeTone.on,
        action: 'Đang biên dịch…',
      ),
      OfficeActor(
        id: 'task:walker-1',
        rank: OfficeRank.staff,
        taskId: 'walker-1',
        title: 'Nhân viên di chuyển',
        role: 'backend',
        model: 'agy:gemini-4-neon-high',
        provider: 'agy',
        zone: walkerZone,
        deskSlot: 1,
        activity: walkerActivity,
        tone: OfficeTone.on,
      ),
      const OfficeActor(
        id: 'task:lounge-1',
        rank: OfficeRank.staff,
        taskId: 'lounge-1',
        title: 'Nghỉ giải trí',
        role: 'backend',
        model: 'codex:gpt-5-codex-medium',
        provider: 'codex',
        zone: OfficeZone.lounge,
        deskSlot: 2,
        activity: OfficeActivity.done,
        tone: OfficeTone.done,
      ),
    ],
    lobbyQueueCount: 1,
    doneCount: 1,
    overflowCount: overflowCount,
    runningCount: 2,
    totalCount: 4,
    planStatus: 'executing',
    locked: locked,
    pendingDecision: false,
    loungeCount: 1,
  );
}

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

void _setSurfaceSize(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

/// Cache nền dựng chia khung (mỗi khung một bước) nên bake chỉ có sau vài khung.
Future<void> _pumpUntilBake(
  WidgetTester tester, {
  OfficeBakeLevel? ready,
  int maxFrames = 80,
}) async {
  for (var i = 0; i < maxFrames; i++) {
    final bake = _floorPainter(tester).bake;
    if (bake != null && (ready == null || bake.isReady(ready))) return;
    await tester.pump();
  }
}

OfficeFloorPainter _floorPainter(WidgetTester tester) {
  final paint = tester.widget<CustomPaint>(
    find.byKey(const ValueKey('office-floor-paint')),
  );
  return paint.painter! as OfficeFloorPainter;
}

OfficeActorSpritePainter _spritePainter(WidgetTester tester, String actorId) {
  final paint = tester.widget<CustomPaint>(
    find.byKey(ValueKey('office-actor-paint-$actorId')),
  );
  return paint.painter! as OfficeActorSpritePainter;
}

Future<Uint8List> _renderSpriteBytes({
  required OfficeActor actor,
  OfficeLoungeAction? loungeAction,
  OfficeManagerIdleAction? managerIdleAction,
  double phase = 0.0,
  bool decorativeAnimations = true,
  double size = 52.0,
}) async {
  final theme = buildAppTheme(
    seedColor: kDefaultThemeSeed,
    brightness: Brightness.dark,
  );
  final phaseNotifier = ValueNotifier<double>(phase);
  final painter = OfficeActorSpritePainter(
    actor: actor,
    phase: phaseNotifier,
    scheme: theme.colorScheme,
    status: AppStatusColors.dark,
    isDark: true,
    loungeAction: loungeAction,
    managerIdleAction: managerIdleAction,
    decorativeAnimations: decorativeAnimations,
  );

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  final beforeSaves = canvas.getSaveCount();
  painter.paint(canvas, Size(size, size));
  expect(canvas.getSaveCount(), beforeSaves);
  final picture = recorder.endRecording();
  final image = await picture.toImage(size.ceil(), size.ceil());
  final byteData = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  image.dispose();
  picture.dispose();
  phaseNotifier.dispose();
  return byteData!.buffer.asUint8List();
}

List<FrameSample> _jankySamples(int count) => List<FrameSample>.generate(
  count,
  (_) => const FrameSample(
    buildMicros: 28000,
    rasterMicros: 12000,
    totalSpanMicros: 40000,
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late DateTime fakeClock;
  late int registerCalls;
  late int unregisterCalls;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('muop_office_quality_');
    LocalConfigStore.testDirectoryOverride = tempDir;
    fakeClock = DateTime(2026, 12, 30, 14, 0, 0);
    registerCalls = 0;
    unregisterCalls = 0;
    PerfRuntime.resetForTest(
      now: () => fakeClock,
      registerTimings: (_) => registerCalls++,
      unregisterTimings: (_) => unregisterCalls++,
    );
  });

  tearDown(() async {
    // Lượt lưu preference được tạo trong vùng giả lập thời gian của testWidgets
    // nên có thể không bao giờ hoàn tất: chỉ chờ tối đa 1 giây.
    await PerfRuntime.instance.flushPersistForTest().timeout(
      const Duration(seconds: 1),
      onTimeout: () {},
    );
    PerfRuntime.resetForTest();
    LocalConfigStore.resetForTest();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('OfficeActorSprite — decorativeAnimations', () {
    const loungeActor = OfficeActor(
      id: 'lounge-1',
      rank: OfficeRank.staff,
      taskId: 'l1',
      title: 'Nghỉ',
      role: 'frontend',
      model: 'claude-cli:sonnet',
      provider: 'claude-cli',
      zone: OfficeZone.lounge,
      activity: OfficeActivity.done,
      tone: OfficeTone.done,
    );
    const workingActor = OfficeActor(
      id: 'work-1',
      rank: OfficeRank.staff,
      taskId: 'w1',
      title: 'Làm việc',
      role: 'frontend',
      model: 'claude-cli:sonnet',
      provider: 'claude-cli',
      zone: OfficeZone.codingFloor,
      activity: OfficeActivity.working,
      tone: OfficeTone.on,
    );
    const walkingActor = OfficeActor(
      id: 'walk-1',
      rank: OfficeRank.staff,
      taskId: 'wk1',
      title: 'Đi bộ',
      role: 'frontend',
      model: 'agy:pro',
      provider: 'agy',
      zone: OfficeZone.codingFloor,
      activity: OfficeActivity.walkingToDesk,
      tone: OfficeTone.on,
    );
    const idleManager = OfficeActor(
      id: 'manager',
      rank: OfficeRank.manager,
      taskId: '',
      title: 'Trưởng phòng',
      role: 'coordinator',
      model: 'claude-cli:opus',
      provider: 'claude-cli',
      zone: OfficeZone.managerRoom,
      activity: OfficeActivity.idle,
      tone: OfficeTone.off,
    );

    test('officeSpriteNeedsLoopAnimation tắt vòng lặp trang trí nhưng giữ đi bộ và làm việc', () {
      expect(
        officeSpriteNeedsLoopAnimation(
          actor: loungeActor,
          loungeAction: OfficeLoungeAction.coffee,
          decorativeAnimations: true,
        ),
        isTrue,
      );
      expect(
        officeSpriteNeedsLoopAnimation(
          actor: loungeActor,
          loungeAction: OfficeLoungeAction.coffee,
          decorativeAnimations: false,
        ),
        isFalse,
      );
      expect(
        officeSpriteNeedsLoopAnimation(
          actor: idleManager,
          managerIdleAction: OfficeManagerIdleAction.sofa,
          decorativeAnimations: false,
        ),
        isFalse,
      );
      expect(
        officeSpriteNeedsLoopAnimation(
          actor: workingActor,
          decorativeAnimations: false,
        ),
        isTrue,
      );
      expect(
        officeSpriteNeedsLoopAnimation(
          actor: walkingActor,
          decorativeAnimations: false,
        ),
        isTrue,
      );
    });

    test('decorativeAnimations=false tắt hơi nước cà phê và đứng yên dấu chấm chat, còn đi bộ và làm việc vẫn đổi theo pha', () async {
      // Cà phê: không vẽ hơi nước và không nhấp nhô theo pha.
      final coffeeDecoOn = await _renderSpriteBytes(
        actor: loungeActor,
        loungeAction: OfficeLoungeAction.coffee,
        phase: 0.0,
        decorativeAnimations: true,
      );
      final coffeeDecoOffZero = await _renderSpriteBytes(
        actor: loungeActor,
        loungeAction: OfficeLoungeAction.coffee,
        phase: 0.0,
        decorativeAnimations: false,
      );
      final coffeeDecoOffMid = await _renderSpriteBytes(
        actor: loungeActor,
        loungeAction: OfficeLoungeAction.coffee,
        phase: 0.35,
        decorativeAnimations: false,
      );
      expect(coffeeDecoOffZero, isNot(equals(coffeeDecoOn)));
      expect(coffeeDecoOffMid, equals(coffeeDecoOffZero));

      // Bong bóng chat: dấu chấm đứng yên khi decorativeAnimations=false.
      final chatDecoOffZero = await _renderSpriteBytes(
        actor: loungeActor,
        loungeAction: OfficeLoungeAction.chat,
        phase: 0.0,
        decorativeAnimations: false,
      );
      final chatDecoOffMid = await _renderSpriteBytes(
        actor: loungeActor,
        loungeAction: OfficeLoungeAction.chat,
        phase: 0.25,
        decorativeAnimations: false,
      );
      expect(chatDecoOffMid, equals(chatDecoOffZero));

      // Làm việc và đi bộ vẫn hoạt ảnh bình thường dù decorativeAnimations=false.
      final workZero = await _renderSpriteBytes(
        actor: workingActor,
        phase: 0.0,
        decorativeAnimations: false,
      );
      final workMid = await _renderSpriteBytes(
        actor: workingActor,
        phase: 0.125,
        decorativeAnimations: false,
      );
      expect(workMid, isNot(equals(workZero)));

      final walkZero = await _renderSpriteBytes(
        actor: walkingActor,
        phase: 0.0,
        decorativeAnimations: false,
      );
      final walkMid = await _renderSpriteBytes(
        actor: walkingActor,
        phase: 0.25,
        decorativeAnimations: false,
      );
      expect(walkMid, isNot(equals(walkZero)));
    });
  });

  group('OfficeMapView — qualityOverride low vs high', () {
    testWidgets(
      'qualityOverride low ẩn thẻ tên, tắt trang trí nhưng giữ bong bóng hành động, trợ năng, làm việc và đi bộ; không chạm singleton',
      (tester) async {
        _setSurfaceSize(tester, const Size(1280, 800));
        final handle = tester.ensureSemantics();
        final quality = ValueNotifier<PerfQuality>(PerfQuality.low);
        addTearDown(quality.dispose);

        final initialScene = _buildMixedScene(
          walkerZone: OfficeZone.lobby,
          walkerActivity: OfficeActivity.blocked,
        );

        await tester.pumpWidget(
          _wrap(
            child: OfficeMapView(
              scene: initialScene,
              onTaskTap: (_) {},
              clock: () => DateTime.fromMillisecondsSinceEpoch(0),
              qualityOverride: quality,
            ),
          ),
        );
        await tester.pump();

        // Không chạm PerfRuntime singleton khi truyền qualityOverride.
        expect(PerfRuntime.instance.retainCount, 0);
        expect(registerCalls, 0);

        // Kiểm tra thông số lớp nhân vật và mức bake ở low.
        final layerLow = tester.widget<OfficeActorLayer>(
          find.byType(OfficeActorLayer),
        );
        expect(layerLow.spriteFps, PerfQuality.low.spriteFps);
        expect(layerLow.walkFps, PerfQuality.low.walkFps);
        expect(layerLow.decorativeAnimations, isFalse);
        expect(layerLow.showActorTags, isFalse);
        await _pumpUntilBake(tester);
        expect(_floorPainter(tester).bake!.maxLevel, OfficeBakeLevel.mid);

        // Thẻ tên dưới chân bị ẩn.
        expect(
          find.byKey(const ValueKey('office-actor-tag-task:work-1')),
          findsNothing,
        );
        expect(find.text('claude-sonnet-5-5'), findsNothing);

        // Bong bóng hành động và nhãn trợ năng vẫn giữ nguyên.
        expect(
          find.byKey(const ValueKey('office-actor-action-task:work-1')),
          findsOneWidget,
        );
        expect(find.text('Đang biên dịch…'), findsOneWidget);
        expect(
          find.bySemanticsLabel(
            RegExp('Nhân viên.*Xây giao diện.*Đang làm việc.*Đang biên dịch'),
          ),
          findsOneWidget,
        );

        // Sau 300ms ở 4 fps: nhân vật làm việc vẫn tiến pha, còn nhân vật nghỉ
        // giải trí và trưởng phòng nghỉ NPC đứng yên ở pha 0 và tắt trang trí.
        await tester.pump(const Duration(milliseconds: 300));
        expect(
          _spritePainter(tester, 'task:work-1').decorativeAnimations,
          isFalse,
        );
        expect(
          _spritePainter(tester, 'task:lounge-1').decorativeAnimations,
          isFalse,
        );
        expect(_spritePainter(tester, 'manager').decorativeAnimations, isFalse);
        expect(
          _spritePainter(tester, 'task:work-1').phase.value,
          greaterThan(0.0),
        );
        expect(_spritePainter(tester, 'task:lounge-1').phase.value, 0.0);
        expect(_spritePainter(tester, 'manager').phase.value, 0.0);

        // Chuyển nhân viên walker từ sảnh chờ sang bàn làm việc: vẫn đi bộ.
        final startPos = tester.getCenter(
          find.byKey(const ValueKey('office-actor-task:walker-1')),
        );
        final movedScene = _buildMixedScene(
          walkerZone: OfficeZone.codingFloor,
          walkerActivity: OfficeActivity.working,
        );
        await tester.pumpWidget(
          _wrap(
            child: OfficeMapView(
              scene: movedScene,
              onTaskTap: (_) {},
              clock: () => DateTime.fromMillisecondsSinceEpoch(0),
              qualityOverride: quality,
            ),
          ),
        );
        final layerState = tester.state<State<OfficeActorLayer>>(
          find.byType(OfficeActorLayer),
        );
        expect(OfficeActorLayer.debugTickerStates(layerState).walk, isTrue);

        await tester.pump(const Duration(milliseconds: 350));
        final midPos = tester.getCenter(
          find.byKey(const ValueKey('office-actor-task:walker-1')),
        );
        expect((midPos - startPos).distance, greaterThan(1.0));

        await tester.pump(const Duration(seconds: 4));
        final endPos = tester.getCenter(
          find.byKey(const ValueKey('office-actor-task:walker-1')),
        );
        expect((endPos - startPos).distance, greaterThan(10.0));
        expect(OfficeActorLayer.debugTickerStates(layerState).walk, isFalse);

        // Nâng lên high: thẻ tên hiện lại, hoạt ảnh trang trí hoạt động như cũ.
        quality.value = PerfQuality.high;
        await tester.pump();

        final layerHigh = tester.widget<OfficeActorLayer>(
          find.byType(OfficeActorLayer),
        );
        expect(layerHigh.spriteFps, PerfQuality.high.spriteFps);
        expect(layerHigh.walkFps, PerfQuality.high.walkFps);
        expect(layerHigh.decorativeAnimations, isTrue);
        expect(layerHigh.showActorTags, isTrue);
        await _pumpUntilBake(tester);
        expect(_floorPainter(tester).bake!.maxLevel, OfficeBakeLevel.high);
        expect(
          find.byKey(const ValueKey('office-actor-tag-task:work-1')),
          findsOneWidget,
        );

        await tester.pump(const Duration(milliseconds: 250));
        expect(
          _spritePainter(tester, 'task:lounge-1').phase.value,
          greaterThan(0.0),
        );
        expect(_spritePainter(tester, 'manager').phase.value, greaterThan(0.0));
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        expect(PerfRuntime.instance.retainCount, 0);
        expect(unregisterCalls, 0);
        handle.dispose();
      },
    );

    testWidgets(
      'hạ maxBakeLevel từ high xuống thấp giải phóng bake cũ và chặn nướng mức cao',
      (tester) async {
        _setSurfaceSize(tester, const Size(1280, 800));
        final quality = ValueNotifier<PerfQuality>(PerfQuality.high);
        addTearDown(quality.dispose);

        await tester.pumpWidget(
          _wrap(
            disableAnimations: true,
            child: OfficeMapView(
              scene: _buildMixedScene(),
              onTaskTap: (_) {},
              qualityOverride: quality,
            ),
          ),
        );
        await _pumpUntilBake(tester, ready: OfficeBakeLevel.mid);

        // Phóng vào 2.0x để đẩy bakeLevel lên high.
        final viewer = tester.widget<InteractiveViewer>(
          find.byKey(const ValueKey('office-map-interactive-viewer')),
        );
        viewer.onInteractionStart!(ScaleStartDetails());
        viewer.transformationController!.value = Matrix4.diagonal3Values(
          2.0,
          2.0,
          2.0,
        );
        viewer.onInteractionEnd!(ScaleEndDetails());
        await tester.pump();

        final painterHigh = _floorPainter(tester);
        final highBake = painterHigh.bake!;
        expect(highBake.maxLevel, OfficeBakeLevel.high);
        expect(painterHigh.bakeLevel!.value, OfficeBakeLevel.high);
        // Mức 2.0x (≈57 MB) chỉ vừa ngân sách khi giải phóng mức 1.0x; nướng
        // xong sau vài chục khung và trong lúc chờ painter vẽ vector (vẫn nét).
        await _pumpUntilBake(tester, ready: OfficeBakeLevel.high);
        expect(highBake.isReady(OfficeBakeLevel.high), isTrue);
        expect(highBake.isReady(OfficeBakeLevel.mid), isFalse);
        final bytesWithMid = highBake.bakedBytes;
        expect(bytesWithMid, greaterThan(0));

        // Hạ chất lượng sang low (maxBakeLevel = 1 -> mid): bake cũ bị dispose,
        // bake mới chỉ tối đa mid và bakeLevel hạ về mid.
        quality.value = PerfQuality.low;
        await tester.pump();

        final painterLow = _floorPainter(tester);
        final midBake = painterLow.bake!;
        expect(identical(midBake, highBake), isFalse);
        expect(highBake.isDisposed, isTrue);
        expect(highBake.bakedBytes, 0);
        expect(midBake.maxLevel, OfficeBakeLevel.mid);
        expect(painterLow.bakeLevel!.value, OfficeBakeLevel.mid);

        await _pumpUntilBake(tester, ready: OfficeBakeLevel.mid);
        expect(midBake.isReady(OfficeBakeLevel.high), isFalse);

        // Hạ tiếp maxBakeLevel = 0 (low): giải phóng mức mid, chỉ giữ mức low.
        quality.value = const PerfQuality(
          spriteFps: 4,
          walkFps: 8,
          decorativeAnimations: false,
          showActorTags: false,
          maxBakeLevel: 0,
        );
        await tester.pump();

        final painterMin = _floorPainter(tester);
        final lowOnlyBake = painterMin.bake!;
        expect(midBake.isDisposed, isTrue);
        expect(lowOnlyBake.maxLevel, OfficeBakeLevel.low);
        expect(painterMin.bakeLevel!.value, OfficeBakeLevel.low);

        await _pumpUntilBake(tester, ready: OfficeBakeLevel.low);
        expect(lowOnlyBake.isReady(OfficeBakeLevel.low), isTrue);
        expect(lowOnlyBake.isReady(OfficeBakeLevel.mid), isFalse);
        expect(lowOnlyBake.bakedBytes, lessThan(bytesWithMid));
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('OfficeMapView — PerfRuntime retain/release và chip Chế độ nhẹ', () {
    testWidgets(
      'retain khi mở, tự hạ mức theo FrameGovernor, bấm chip Chế độ nhẹ đổi tại chỗ và release khi đóng',
      (tester) async {
        _setSurfaceSize(tester, const Size(1280, 800));
        expect(PerfRuntime.instance.retainCount, 0);
        expect(registerCalls, 0);

        await tester.pumpWidget(
          _wrap(
            disableAnimations: true,
            child: OfficeMapView(
              scene: _buildMixedScene(),
              onTaskTap: (_) {},
              clock: () => DateTime.fromMillisecondsSinceEpoch(0),
            ),
          ),
        );
        await tester.pump();

        // Mặc định là high và đã retain PerfRuntime.
        expect(PerfRuntime.instance.retainCount, 1);
        expect(registerCalls, 1);
        expect(unregisterCalls, 0);
        final initialLayer = tester.widget<OfficeActorLayer>(
          find.byType(OfficeActorLayer),
        );
        expect(initialLayer.spriteFps, PerfQuality.high.spriteFps);
        expect(initialLayer.walkFps, PerfQuality.high.walkFps);
        expect(initialLayer.decorativeAnimations, isTrue);
        expect(initialLayer.showActorTags, isTrue);
        expect(find.text('Tự động'), findsOneWidget);

        // Nạp mẫu khung giật => tự hạ sang medium và HUD hiện 'Tự động · nhẹ'.
        PerfRuntime.instance.handleFrameSamples(_jankySamples(45));
        await tester.pump();

        expect(PerfRuntime.instance.tier.value, PerfTier.medium);
        expect(find.text('Tự động · nhẹ'), findsOneWidget);
        final mediumLayer = tester.widget<OfficeActorLayer>(
          find.byType(OfficeActorLayer),
        );
        expect(mediumLayer.spriteFps, PerfQuality.medium.spriteFps);
        expect(mediumLayer.walkFps, PerfQuality.medium.walkFps);
        expect(mediumLayer.decorativeAnimations, isFalse);
        expect(mediumLayer.showActorTags, isTrue);

        // Bấm chip Chế độ nhẹ => chuyển sang Nhẹ (low), ẩn thẻ tên và lưu bền.
        await tester.tap(find.byKey(const ValueKey('office-hud-light-mode')));
        await tester.pump();

        expect(PerfRuntime.instance.preference.value, PerfPreference.light);
        expect(find.text('Nhẹ'), findsOneWidget);
        final lowLayer = tester.widget<OfficeActorLayer>(
          find.byType(OfficeActorLayer),
        );
        expect(lowLayer.spriteFps, PerfQuality.low.spriteFps);
        expect(lowLayer.walkFps, PerfQuality.low.walkFps);
        expect(lowLayer.showActorTags, isFalse);
        expect(
          find.byKey(const ValueKey('office-actor-tag-task:work-1')),
          findsNothing,
        );

        // Việc lưu bền preference ra file đã được kiểm ở frame_governor_test
        // (IO thật không chạy được trong vùng giả lập thời gian của testWidgets).

        // Bấm lại chip => quay về Tự động (đang medium nên hiện 'Tự động · nhẹ').
        await tester.tap(find.byKey(const ValueKey('office-hud-light-mode')));
        await tester.pump();
        expect(PerfRuntime.instance.preference.value, PerfPreference.auto);
        expect(find.text('Tự động · nhẹ'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('office-actor-tag-task:work-1')),
          findsOneWidget,
        );

        // Đóng view => release PerfRuntime và gỡ callback.
        await tester.pumpWidget(const SizedBox.shrink());
        expect(PerfRuntime.instance.retainCount, 0);
        expect(unregisterCalls, 1);
        expect(PerfRuntime.instance.tier.value, PerfTier.high);
        expect(tester.takeException(), isNull);
      },
    );

    for (final viewport in const [Size(1280, 800), Size(360, 640)]) {
      final label = '${viewport.width.toInt()}x${viewport.height.toInt()}';
      testWidgets('không overflow ở $label trong chế độ Tự động · nhẹ và Nhẹ', (
        tester,
      ) async {
        _setSurfaceSize(tester, viewport);

        await tester.pumpWidget(
          _wrap(
            size: viewport,
            disableAnimations: true,
            child: OfficeMapView(
              scene: _buildMixedScene(locked: true, overflowCount: 3),
              planStatusLabel: 'Đang thực thi kế hoạch',
              onTaskTap: (_) {},
              onShowGraph: () {},
              onShowEvents: () {},
            ),
          ),
        );
        await tester.pump();

        // Hạ tự động sang medium ('Tự động · nhẹ' dài nhất).
        PerfRuntime.instance.handleFrameSamples(_jankySamples(45));
        await tester.pump();
        expect(find.text('Tự động · nhẹ'), findsOneWidget);
        final chipRectAuto = tester.getRect(
          find.byKey(const ValueKey('office-hud-light-mode')),
        );
        expect(chipRectAuto.right, lessThanOrEqualTo(viewport.width));
        expect(tester.takeException(), isNull);

        // Chuyển sang Nhẹ.
        await tester.tap(find.byKey(const ValueKey('office-hud-light-mode')));
        await tester.pump();
        expect(find.text('Nhẹ'), findsOneWidget);
        final chipRectLight = tester.getRect(
          find.byKey(const ValueKey('office-hud-light-mode')),
        );
        expect(chipRectLight.right, lessThanOrEqualTo(viewport.width));
        expect(tester.takeException(), isNull);
      });
    }
  });
}
