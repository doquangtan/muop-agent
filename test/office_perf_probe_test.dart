import 'dart:io' show Platform;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/perf/frame_governor.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/presentation/office_actor_layer.dart';
import 'package:muop_agent/features/office_map/presentation/office_floor_painter.dart';
import 'package:muop_agent/features/office_map/presentation/office_layout.dart';
import 'package:muop_agent/features/office_map/presentation/office_map_view.dart';
import 'package:muop_agent/features/office_map/presentation/office_world_bake.dart';

const double _kScenePadding = 76.0;
const Size _kViewportSize = Size(1280, 800);
const int _kMaxWarmupFrames = 60;
// Trước tối ưu: 89 lớp. Đo thực tế sau tối ưu (2026-12-30): 41; ngưỡng 48 chừa biên.
const int _kMaxCompositorLayers = 48;
const int _kMaxActorRepaintBoundaries = 2;

final bool _runPerfBenchmarks = Platform.environment['OFFICE_PERF'] == '1';

const Map<OfficeZone, String> _kSampleLabels = <OfficeZone, String>{
  OfficeZone.managerRoom: 'Trưởng phòng',
  OfficeZone.meetingRoom: 'Phòng họp',
  OfficeZone.codingFloor: 'Khu lập trình',
  OfficeZone.qcRoom: 'Phòng QC',
  OfficeZone.docsRoom: 'Tài liệu · 8 xong',
  OfficeZone.lobby: 'Sảnh chờ',
  OfficeZone.lounge: 'Phòng giải trí',
};

({
  OfficeLayout layout,
  Offset origin,
  Size worldSize,
  ColorScheme scheme,
  AppStatusColors status,
})
_buildFloorFixture({Brightness brightness = Brightness.dark}) {
  final theme = buildAppTheme(
    seedColor: kDefaultThemeSeed,
    brightness: brightness,
  );
  final layout = OfficeLayout();
  final origin = Offset(
    -layout.screenBounds.left + _kScenePadding,
    -layout.screenBounds.top + _kScenePadding,
  );
  final worldSize = Size(
    layout.screenBounds.width + _kScenePadding * 2,
    layout.screenBounds.height + _kScenePadding * 2,
  );
  return (
    layout: layout,
    origin: origin,
    worldSize: worldSize,
    scheme: theme.colorScheme,
    status: theme.extension<AppStatusColors>()!,
  );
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

Widget _wrapMapView({
  required Widget child,
  Size size = _kViewportSize,
  Brightness brightness = Brightness.dark,
  bool disableAnimations = false,
}) {
  return MaterialApp(
    theme: buildAppTheme(seedColor: kDefaultThemeSeed, brightness: brightness),
    home: MediaQuery(
      data: MediaQueryData(
        size: size,
        devicePixelRatio: 1.0,
        disableAnimations: disableAnimations,
      ),
      child: Scaffold(body: child),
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

int _countElements(Element root) {
  var count = 1;
  root.visitChildren((child) {
    count += _countElements(child);
  });
  return count;
}

OfficeFloorPainter? _currentFloorPainter(WidgetTester tester) {
  final finder = find.byKey(const ValueKey('office-floor-paint'));
  if (finder.evaluate().isEmpty) return null;
  final paint = tester.widget<CustomPaint>(finder);
  return paint.painter as OfficeFloorPainter?;
}

Future<int> _pumpUntilLowBakeReady(WidgetTester tester) async {
  for (var frame = 0; frame < _kMaxWarmupFrames; frame++) {
    final painter = _currentFloorPainter(tester);
    final bake = painter?.bake;
    if (painter != null &&
        painter.isCacheReady &&
        bake != null &&
        bake.isReady(OfficeBakeLevel.low)) {
      return frame;
    }
    await tester.pump();
  }
  return _kMaxWarmupFrames;
}

ui.Picture _recordPainterPicture(
  OfficeFloorPainter painter,
  Size worldSize, {
  double scale = 1.0,
}) {
  final width = (worldSize.width * scale).ceil();
  final height = (worldSize.height * scale).ceil();
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(
    recorder,
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
  );
  if (scale != 1.0) {
    canvas.scale(scale, scale);
  }
  painter.paint(canvas, worldSize);
  return recorder.endRecording();
}

int _median(List<int> values) {
  final sorted = List<int>.from(values)..sort();
  return sorted[sorted.length ~/ 2];
}

int _percentile(List<int> values, int percentile) {
  final sorted = List<int>.from(values)..sort();
  final index = ((percentile * (sorted.length - 1)) / 100).round();
  return sorted[index.clamp(0, sorted.length - 1)];
}

String _ms(int micros) => (micros / 1000.0).toStringAsFixed(2);

Future<int> _medianRasterMicros({
  required WidgetTester tester,
  required ui.Picture picture,
  required int width,
  required int height,
  int runs = 5,
}) async {
  final samples = <int>[];
  for (var i = 0; i < runs; i++) {
    final elapsed = await tester.runAsync<int>(() async {
      final sw = Stopwatch()..start();
      final image = await picture.toImage(width, height);
      sw.stop();
      image.dispose();
      return sw.elapsedMicroseconds;
    });
    samples.add(elapsed!);
  }
  return _median(samples);
}

void main() {
  setUp(OfficeFloorPainter.clearCacheForTest);
  tearDown(OfficeFloorPainter.clearCacheForTest);

  group('OfficeMapView — ràng buộc cấu trúc chống hồi quy', () {
    testWidgets(
      'cảnh 17 nhân vật giữ lớp compositor <= $_kMaxCompositorLayers và RepaintBoundary dưới OfficeActorLayer <= $_kMaxActorRepaintBoundaries',
      (tester) async {
        _configureSurface(tester, _kViewportSize);
        final quality = ValueNotifier<PerfQuality>(PerfQuality.high);
        addTearDown(quality.dispose);

        await tester.pumpWidget(
          _wrapMapView(
            child: OfficeMapView(
              scene: _buildSeventeenActorScene(),
              onTaskTap: (_) {},
              clock: () => DateTime.fromMillisecondsSinceEpoch(0),
              qualityOverride: quality,
            ),
          ),
        );

        await _pumpUntilLowBakeReady(tester);
        await tester.pump();

        final layerCount = _countLayers(
          tester.binding.renderViews.first.debugLayer,
        );
        final actorBoundaries = find
            .descendant(
              of: find.byType(OfficeActorLayer),
              matching: find.byType(RepaintBoundary),
            )
            .evaluate()
            .length;

        expect(
          layerCount,
          lessThanOrEqualTo(_kMaxCompositorLayers),
          reason:
              'Số lớp compositor của OfficeMapView vượt $_kMaxCompositorLayers (thực tế: $layerCount)',
        );
        expect(
          actorBoundaries,
          lessThanOrEqualTo(_kMaxActorRepaintBoundaries),
          reason:
              'Số RepaintBoundary dưới OfficeActorLayer vượt $_kMaxActorRepaintBoundaries (thực tế: $actorBoundaries)',
        );
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        OfficeFloorPainter.clearCacheForTest();
      },
    );

    testWidgets(
      'nền bitmap low sẵn sàng trong tối đa $_kMaxWarmupFrames khung và painter vẽ không lỗi',
      (tester) async {
        _configureSurface(tester, _kViewportSize);
        final quality = ValueNotifier<PerfQuality>(PerfQuality.high);
        addTearDown(quality.dispose);

        await tester.pumpWidget(
          _wrapMapView(
            child: OfficeMapView(
              scene: _buildSeventeenActorScene(),
              onTaskTap: (_) {},
              clock: () => DateTime.fromMillisecondsSinceEpoch(0),
              qualityOverride: quality,
            ),
          ),
        );

        final frames = await _pumpUntilLowBakeReady(tester);
        final floorPainter = _currentFloorPainter(tester);
        expect(floorPainter, isNotNull);
        expect(floorPainter!.isCacheReady, isTrue);
        expect(floorPainter.bake, isNotNull);
        expect(
          floorPainter.bake!.isReady(OfficeBakeLevel.low),
          isTrue,
          reason:
              'Nền bitmap mức low phải sẵn sàng trong $_kMaxWarmupFrames khung (đã pump: $frames)',
        );

        final worldSize = floorPainter.bake!.worldSize;
        final picture = _recordPainterPicture(floorPainter, worldSize);
        picture.dispose();
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        OfficeFloorPainter.clearCacheForTest();
      },
    );

    testWidgets('lần paint đầu của painter lạnh không dựng đầy đủ cache', (
      tester,
    ) async {
      final f = _buildFloorFixture();
      final coldPainter = OfficeFloorPainter(
        layout: f.layout,
        origin: f.origin,
        scheme: f.scheme,
        status: f.status,
        isDark: true,
        zoneLabels: _kSampleLabels,
      );

      expect(coldPainter.isCacheReady, isFalse);

      final picture = _recordPainterPicture(coldPainter, f.worldSize);
      picture.dispose();

      expect(coldPainter.isCacheReady, isFalse);
      expect(OfficeFloorPainter.isColdBuildInProgress, isTrue);
      expect(OfficeFloorPainter.activeBuildCompletedStepsForTest, 0);
      expect(tester.takeException(), isNull);

      OfficeFloorPainter.clearCacheForTest();
    });
  });

  if (_runPerfBenchmarks) {
    group('OFFICE_PERF=1 — bộ đo hiệu năng Văn phòng', () {
      testWidgets('đo dựng cache, raster vector/bitmap, đếm cây và 120 khung', (
        tester,
      ) async {
        final lines = <String>[];
        final f = _buildFloorFixture();

        // 1. Dựng cache lạnh đồng bộ và đo paint khi cache trúng.
        OfficeFloorPainter.clearCacheForTest();
        final coldSyncPainter = OfficeFloorPainter(
          layout: f.layout,
          origin: f.origin,
          scheme: f.scheme,
          status: f.status,
          isDark: true,
          zoneLabels: _kSampleLabels,
          syncBuildForTest: true,
        );
        final coldSw = Stopwatch()..start();
        final coldPic = _recordPainterPicture(coldSyncPainter, f.worldSize);
        coldSw.stop();
        coldPic.dispose();
        lines.add(
          'floor_cold_sync_build_ms=${_ms(coldSw.elapsedMicroseconds)}',
        );

        final warmPainter = OfficeFloorPainter(
          layout: f.layout,
          origin: f.origin,
          scheme: f.scheme,
          status: f.status,
          isDark: true,
          zoneLabels: _kSampleLabels,
        );
        expect(warmPainter.isCacheReady, isTrue);
        final warmPaintSamples = <int>[];
        for (var i = 0; i < 5; i++) {
          final sw = Stopwatch()..start();
          final pic = _recordPainterPicture(warmPainter, f.worldSize);
          sw.stop();
          pic.dispose();
          warmPaintSamples.add(sw.elapsedMicroseconds);
        }
        lines.add(
          'floor_cache_hit_paint_p50_ms=${_ms(_median(warmPaintSamples))}',
        );

        // 2. Raster nền vector và nền bitmap ở 0.4x, 1.0x, 2.0x (trung vị 5 lần).
        final sources = warmPainter.bakeSources(f.worldSize);
        const probes = <({String label, double scale, OfficeBakeLevel level})>[
          (label: '0.4x', scale: 0.4, level: OfficeBakeLevel.low),
          (label: '1.0x', scale: 1.0, level: OfficeBakeLevel.mid),
          (label: '2.0x', scale: 2.0, level: OfficeBakeLevel.high),
        ];

        for (final probe in probes) {
          final w = (f.worldSize.width * probe.scale).ceil();
          final h = (f.worldSize.height * probe.scale).ceil();

          final vecPic = _recordPainterPicture(
            warmPainter,
            f.worldSize,
            scale: probe.scale,
          );
          final vecMicros = await _medianRasterMicros(
            tester: tester,
            picture: vecPic,
            width: w,
            height: h,
          );
          vecPic.dispose();
          lines.add(
            'raster_vector_${probe.label}_${w}x${h}_p50_ms=${_ms(vecMicros)}',
          );

          final bake = OfficeWorldBake(
            floor: sources.floor,
            scene: sources.scene,
            worldSize: sources.worldSize,
          );
          final bakeLevel = ValueNotifier<OfficeBakeLevel>(probe.level);
          try {
            bake.request(probe.level);
            for (
              var i = 0;
              i < _kMaxWarmupFrames && !bake.isReady(probe.level);
              i++
            ) {
              await tester.pump();
            }
            if (bake.isReady(probe.level)) {
              final bakedPainter = OfficeFloorPainter(
                layout: f.layout,
                origin: f.origin,
                scheme: f.scheme,
                status: f.status,
                isDark: true,
                zoneLabels: _kSampleLabels,
                bake: bake,
                bakeLevel: bakeLevel,
              );
              final bakedPic = _recordPainterPicture(
                bakedPainter,
                f.worldSize,
                scale: probe.scale,
              );
              final bakedMicros = await _medianRasterMicros(
                tester: tester,
                picture: bakedPic,
                width: w,
                height: h,
              );
              bakedPic.dispose();
              lines.add(
                'raster_baked_${probe.label}_${probe.level.name}_${w}x${h}_p50_ms=${_ms(bakedMicros)}',
              );
            } else {
              lines.add(
                'raster_baked_${probe.label}_${probe.level.name}=not_ready',
              );
            }
          } finally {
            bakeLevel.dispose();
            bake.dispose();
          }
        }

        // 3. Đếm cây widget/lớp và đo 120 khung 16ms của OfficeMapView (17 nhân vật).
        _configureSurface(tester, _kViewportSize);
        final quality = ValueNotifier<PerfQuality>(PerfQuality.high);
        addTearDown(quality.dispose);

        await tester.pumpWidget(
          _wrapMapView(
            child: OfficeMapView(
              scene: _buildSeventeenActorScene(),
              onTaskTap: (_) {},
              clock: () => DateTime.fromMillisecondsSinceEpoch(0),
              qualityOverride: quality,
            ),
          ),
        );
        final warmupFrames = await _pumpUntilLowBakeReady(tester);
        await tester.pump();

        final viewFinder = find.byType(OfficeMapView);
        final elements = _countElements(tester.element(viewFinder));
        final customPaints = find
            .descendant(of: viewFinder, matching: find.byType(CustomPaint))
            .evaluate()
            .length;
        final repaintBoundaries = find
            .descendant(of: viewFinder, matching: find.byType(RepaintBoundary))
            .evaluate()
            .length;
        final actorBoundaries = find
            .descendant(
              of: find.byType(OfficeActorLayer),
              matching: find.byType(RepaintBoundary),
            )
            .evaluate()
            .length;
        final texts = find
            .descendant(of: viewFinder, matching: find.byType(Text))
            .evaluate()
            .length;
        final layers = _countLayers(
          tester.binding.renderViews.first.debugLayer,
        );

        lines.add('warmup_frames_to_low_bake=$warmupFrames');
        lines.add('elements=$elements');
        lines.add('custom_paints=$customPaints');
        lines.add('repaint_boundaries=$repaintBoundaries');
        lines.add('actor_repaint_boundaries=$actorBoundaries');
        lines.add('texts=$texts');
        lines.add('compositor_layers=$layers');

        final pumpMicros = <int>[];
        var totalMicros = 0;
        for (var i = 0; i < 120; i++) {
          final sw = Stopwatch()..start();
          await tester.pump(const Duration(milliseconds: 16));
          sw.stop();
          pumpMicros.add(sw.elapsedMicroseconds);
          totalMicros += sw.elapsedMicroseconds;
        }
        final avgMicros = totalMicros ~/ pumpMicros.length;
        lines.add(
          'pump_120x16ms_avg=${_ms(avgMicros)}ms '
          'p50=${_ms(_percentile(pumpMicros, 50))}ms '
          'p90=${_ms(_percentile(pumpMicros, 90))}ms '
          'max=${_ms(_percentile(pumpMicros, 100))}ms',
        );

        // ignore: avoid_print
        print('PERF>>>\n${lines.join('\n')}\n<<<PERF');

        await tester.pumpWidget(const SizedBox.shrink());
        OfficeFloorPainter.clearCacheForTest();
      });
    });
  }
}
