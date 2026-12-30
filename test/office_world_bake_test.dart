import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/presentation/office_floor_painter.dart';
import 'package:muop_agent/features/office_map/presentation/office_layout.dart';
import 'package:muop_agent/features/office_map/presentation/office_map_view.dart';
import 'package:muop_agent/features/office_map/presentation/office_world_bake.dart';

const double _kScenePadding = 76.0;

OfficeScene _sampleScene() => const OfficeScene(
  actors: [
    OfficeActor(
      id: 'manager',
      rank: OfficeRank.manager,
      taskId: '',
      title: 'Trưởng phòng',
      role: 'coordinator',
      model: 'claude-cli:opus',
      provider: 'claude-cli',
      zone: OfficeZone.managerRoom,
      activity: OfficeActivity.idle,
      tone: OfficeTone.on,
    ),
    OfficeActor(
      id: 'task:dev1',
      rank: OfficeRank.staff,
      taskId: 'dev1',
      title: 'Tối ưu nền văn phòng',
      role: 'frontend',
      model: 'agy:pro',
      provider: 'agy',
      zone: OfficeZone.codingFloor,
      deskSlot: 0,
      activity: OfficeActivity.working,
      tone: OfficeTone.on,
    ),
  ],
  lobbyQueueCount: 2,
  doneCount: 3,
  overflowCount: 0,
  runningCount: 1,
  totalCount: 6,
  planStatus: 'executing',
  locked: false,
  pendingDecision: false,
  loungeCount: 0,
);

ui.Picture _solidRectPicture(Rect rect, Color color) {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(rect, Paint()..color = color);
  return recorder.endRecording();
}

Future<Uint8List> _renderPainterToRgba({
  required WidgetTester tester,
  required OfficeFloorPainter painter,
  required Size worldSize,
  required int width,
  required int height,
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(
    recorder,
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
  );
  canvas.scale(width / worldSize.width, height / worldSize.height);
  painter.paint(canvas, worldSize);
  final picture = recorder.endRecording();
  final image = picture.toImageSync(width, height);
  picture.dispose();
  try {
    final data = await tester.runAsync(
      () => image.toByteData(format: ui.ImageByteFormat.rawRgba),
    );
    return data!.buffer.asUint8List();
  } finally {
    image.dispose();
  }
}

Widget _wrapView({
  required Widget child,
  Size size = const Size(1280, 800),
  Brightness brightness = Brightness.dark,
  bool highContrast = false,
  bool disableAnimations = false,
  double devicePixelRatio = 1.0,
}) {
  return MaterialApp(
    theme: buildAppTheme(seedColor: kDefaultThemeSeed, brightness: brightness),
    home: MediaQuery(
      data: MediaQueryData(
        size: size,
        devicePixelRatio: devicePixelRatio,
        highContrast: highContrast,
        disableAnimations: disableAnimations,
      ),
      child: Scaffold(body: child),
    ),
  );
}

void main() {
  group('bakeLevelForScale — làm tròn lên và trễ hysteresis', () {
    test('chọn mức nhỏ nhất có độ phân giải >= nhu cầu', () {
      expect(bakeLevelForScale(0.25), OfficeBakeLevel.low);
      expect(bakeLevelForScale(0.50), OfficeBakeLevel.low);
      expect(bakeLevelForScale(0.51), OfficeBakeLevel.mid);
      expect(bakeLevelForScale(0.60), OfficeBakeLevel.mid);
      expect(bakeLevelForScale(1.00), OfficeBakeLevel.mid);
      expect(bakeLevelForScale(1.01), OfficeBakeLevel.high);
      expect(bakeLevelForScale(1.40), OfficeBakeLevel.high);
      expect(bakeLevelForScale(2.50), OfficeBakeLevel.high);
      expect(bakeLevelForScale(0.0), OfficeBakeLevel.low);
      expect(bakeLevelForScale(-0.5), OfficeBakeLevel.low);
      expect(bakeLevelForScale(double.nan), OfficeBakeLevel.mid);
      expect(
        bakeLevelForScale(double.infinity, current: OfficeBakeLevel.high),
        OfficeBakeLevel.high,
      );
    });

    test('hệ số pixelScale của 3 mức đúng 0.5, 1.0, 2.0', () {
      expect(OfficeBakeLevel.low.pixelScale, 0.5);
      expect(OfficeBakeLevel.mid.pixelScale, 1.0);
      expect(OfficeBakeLevel.high.pixelScale, 2.0);
    });

    test('không bao giờ phóng bản nướng quá 5% so với nhu cầu khi đổi mức', () {
      for (final current in OfficeBakeLevel.values) {
        for (var s = 0.1; s <= 2.0; s += 0.01) {
          final level = bakeLevelForScale(s, current: current);
          expect(
            s,
            lessThanOrEqualTo(level.pixelScale * 1.05 + 1e-9),
            reason: 'scale=$s current=$current -> $level bị phóng quá 5%',
          );
        }
      }
    });

    test(
      'lên mức khi vượt mức hiện tại quá 5%, không nhấp nháy quanh ranh',
      () {
        var level = OfficeBakeLevel.low;
        for (final scale in const [0.45, 0.50, 0.52, 0.524, 0.48]) {
          level = bakeLevelForScale(scale, current: level);
          expect(
            level,
            OfficeBakeLevel.low,
            reason: 'scale=$scale vẫn giữ low',
          );
        }
        level = bakeLevelForScale(0.53, current: level);
        expect(level, OfficeBakeLevel.mid);

        // Từ mid, dao động quanh 0.5 vẫn giữ mid (ảnh vẫn nét), chỉ hạ khi
        // thấp hơn 0.5 * 0.85 = 0.425.
        for (final scale in const [0.50, 0.46, 0.43, 0.52, 0.60]) {
          level = bakeLevelForScale(scale, current: level);
          expect(
            level,
            OfficeBakeLevel.mid,
            reason: 'scale=$scale vẫn giữ mid',
          );
        }
        level = bakeLevelForScale(0.42, current: level);
        expect(level, OfficeBakeLevel.low);
      },
    );

    test('mid <-> high quanh 1.0 có trễ tương tự', () {
      var level = OfficeBakeLevel.mid;
      for (final scale in const [0.90, 1.00, 1.04, 1.05, 0.98]) {
        level = bakeLevelForScale(scale, current: level);
        expect(level, OfficeBakeLevel.mid, reason: 'scale=$scale vẫn giữ mid');
      }
      level = bakeLevelForScale(1.06, current: level);
      expect(level, OfficeBakeLevel.high);

      // Từ high, chỉ hạ về mid khi thấp hơn 1.0 * 0.85 = 0.85.
      for (final scale in const [1.20, 1.00, 0.90, 0.86]) {
        level = bakeLevelForScale(scale, current: level);
        expect(
          level,
          OfficeBakeLevel.high,
          reason: 'scale=$scale vẫn giữ high',
        );
      }
      level = bakeLevelForScale(0.84, current: level);
      expect(level, OfficeBakeLevel.mid);
    });

    test('nhảy bậc thẳng low <-> high khi scale thay đổi mạnh', () {
      expect(
        bakeLevelForScale(2.0, current: OfficeBakeLevel.low),
        OfficeBakeLevel.high,
      );
      expect(
        bakeLevelForScale(0.4, current: OfficeBakeLevel.high),
        OfficeBakeLevel.low,
      );
    });
  });

  group('OfficeWorldBake — nhường chỗ và chọn bản đủ nét', () {
    const worldSize = Size(1944, 912);

    (ui.Picture, ui.Picture) pictures() {
      final floor = _solidRectPicture(
        const Rect.fromLTWH(0, 0, 1944, 912),
        const Color(0xFF445566),
      );
      final scene = _solidRectPicture(
        const Rect.fromLTWH(100, 100, 300, 200),
        const Color(0xFF889900),
      );
      return (floor, scene);
    }

    testWidgets(
      'mức 2.0x vừa ngân sách mặc định nhờ giải phóng mức thấp, không bị bỏ qua',
      (tester) async {
        final (floor, scene) = pictures();
        addTearDown(() {
          floor.dispose();
          scene.dispose();
        });
        final bake = OfficeWorldBake(
          floor: floor,
          scene: scene,
          worldSize: worldSize,
        );
        addTearDown(bake.dispose);

        bake.request(OfficeBakeLevel.low);
        bake.request(OfficeBakeLevel.mid);
        for (var i = 0; i < 30 && !bake.isReady(OfficeBakeLevel.mid); i++) {
          await tester.pump();
        }
        expect(bake.isReady(OfficeBakeLevel.mid), isTrue);

        // low + mid + high vượt 64 MiB nên cần nhường chỗ cho high.
        bake.request(OfficeBakeLevel.high);
        for (var i = 0; i < 60 && !bake.isReady(OfficeBakeLevel.high); i++) {
          await tester.pump();
        }
        expect(bake.isReady(OfficeBakeLevel.high), isTrue);
        expect(bake.bakedBytes, lessThanOrEqualTo(bake.maxTotalBytes));
        expect(bake.isReady(OfficeBakeLevel.mid), isFalse);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('sharpestReadyFor chỉ trả bản không bị phóng to', (
      tester,
    ) async {
      final (floor, scene) = pictures();
      addTearDown(() {
        floor.dispose();
        scene.dispose();
      });
      final bake = OfficeWorldBake(
        floor: floor,
        scene: scene,
        worldSize: worldSize,
        maxLevel: OfficeBakeLevel.mid,
      );
      addTearDown(bake.dispose);

      // Chưa có gì: vẽ vector.
      expect(bake.sharpestReadyFor(OfficeBakeLevel.low), isNull);

      bake.request(OfficeBakeLevel.low);
      for (var i = 0; i < 20 && !bake.isReady(OfficeBakeLevel.low); i++) {
        await tester.pump();
      }
      expect(bake.sharpestReadyFor(OfficeBakeLevel.low), OfficeBakeLevel.low);
      // Cần mid mà chỉ có low (và mid vẫn nướng được): vector, không phóng low.
      expect(bake.sharpestReadyFor(OfficeBakeLevel.mid), isNull);

      bake.request(OfficeBakeLevel.mid);
      for (var i = 0; i < 20 && !bake.isReady(OfficeBakeLevel.mid); i++) {
        await tester.pump();
      }
      // Cần low mà đã có mid: dùng mid (thu nhỏ vẫn nét).
      expect(bake.sharpestReadyFor(OfficeBakeLevel.low), OfficeBakeLevel.low);
      expect(bake.sharpestReadyFor(OfficeBakeLevel.mid), OfficeBakeLevel.mid);
      // Cần high nhưng maxLevel = mid (Chế độ nhẹ): chấp nhận mid bị phóng.
      expect(bake.sharpestReadyFor(OfficeBakeLevel.high), OfficeBakeLevel.mid);
      expect(tester.takeException(), isNull);
    });
  });

  group('OfficeWorldBake — lưới tile cho 1944x912', () {
    const worldSize = Size(1944, 912);

    test(
      'số cột, hàng và kích thước mỗi cạnh tile <= maxTilePx ở cả 3 mức',
      () {
        final lowSpec = OfficeWorldBake.computeGridSpec(
          worldSize: worldSize,
          level: OfficeBakeLevel.low,
        );
        expect(lowSpec.totalPixelWidth, 972);
        expect(lowSpec.totalPixelHeight, 456);
        expect(lowSpec.cols, 1);
        expect(lowSpec.rows, 1);
        expect(lowSpec.tiles.length, 1);
        expect(lowSpec.totalTileCount, 2);

        final midSpec = OfficeWorldBake.computeGridSpec(
          worldSize: worldSize,
          level: OfficeBakeLevel.mid,
        );
        expect(midSpec.totalPixelWidth, 1944);
        expect(midSpec.totalPixelHeight, 912);
        expect(midSpec.cols, 2);
        expect(midSpec.rows, 1);
        expect(midSpec.tiles.length, 2);
        expect(midSpec.totalTileCount, 4);
        expect(midSpec.tiles.map((t) => t.pixelWidth).toList(), [1024, 920]);
        expect(midSpec.tiles.map((t) => t.pixelHeight).toList(), [912, 912]);

        final highSpec = OfficeWorldBake.computeGridSpec(
          worldSize: worldSize,
          level: OfficeBakeLevel.high,
        );
        expect(highSpec.totalPixelWidth, 3888);
        expect(highSpec.totalPixelHeight, 1824);
        expect(highSpec.cols, 4);
        expect(highSpec.rows, 2);
        expect(highSpec.tiles.length, 8);
        expect(highSpec.totalTileCount, 16);

        for (final spec in [lowSpec, midSpec, highSpec]) {
          var totalArea = 0.0;
          for (final tile in spec.tiles) {
            expect(tile.pixelWidth, lessThanOrEqualTo(1024));
            expect(tile.pixelHeight, lessThanOrEqualTo(1024));
            expect(tile.pixelWidth, greaterThan(0));
            expect(tile.pixelHeight, greaterThan(0));
            totalArea += tile.dstRect.width * tile.dstRect.height;
          }
          expect(totalArea, closeTo(worldSize.width * worldSize.height, 1e-3));
        }
      },
    );

    test('tôn trọng maxTilePx tùy chỉnh nhỏ hơn', () {
      final spec = OfficeWorldBake.computeGridSpec(
        worldSize: worldSize,
        level: OfficeBakeLevel.mid,
        maxTilePx: 512,
      );
      expect(spec.cols, 4);
      expect(spec.rows, 2);
      for (final tile in spec.tiles) {
        expect(tile.pixelWidth, lessThanOrEqualTo(512));
        expect(tile.pixelHeight, lessThanOrEqualTo(512));
      }
    });
  });

  group('OfficeWorldBake — nướng chia nhỏ, ngân sách, lỗi và dispose', () {
    testWidgets('mỗi khung hình chỉ nướng đúng một tile cho tới khi isReady', (
      tester,
    ) async {
      final scheme = buildAppTheme(
        seedColor: kDefaultThemeSeed,
        brightness: Brightness.dark,
      ).colorScheme;
      const worldSize = Size(1944, 912);
      final floor = _solidRectPicture(
        const Rect.fromLTWH(0, 0, 1944, 912),
        scheme.surfaceContainer,
      );
      final scene = _solidRectPicture(
        const Rect.fromLTWH(100, 100, 400, 200),
        scheme.primary,
      );
      addTearDown(() {
        floor.dispose();
        scene.dispose();
      });

      var rasterizeCount = 0;
      var notifyCount = 0;
      final bake = OfficeWorldBake(
        floor: floor,
        scene: scene,
        worldSize: worldSize,
        rasterizer: (pic, w, h) {
          rasterizeCount++;
          return pic.toImageSync(w, h);
        },
      );
      bake.addListener(() => notifyCount++);
      addTearDown(bake.dispose);

      // Mức mid có 2x1 ô cho mỗi lớp => tổng 4 tile => đúng 4 khung hình.
      bake.request(OfficeBakeLevel.mid);
      expect(rasterizeCount, 0);
      expect(bake.isReady(OfficeBakeLevel.mid), isFalse);
      expect(bake.bakedBytes, 0);

      for (var frame = 1; frame <= 3; frame++) {
        await tester.pump();
        expect(rasterizeCount, frame);
        expect(bake.isReady(OfficeBakeLevel.mid), isFalse);
        expect(notifyCount, 0);
        expect(bake.bakedBytes, greaterThan(0));
      }

      await tester.pump();
      expect(rasterizeCount, 4);
      expect(bake.isReady(OfficeBakeLevel.mid), isTrue);
      expect(notifyCount, 1);
      expect(bake.bakedBytes, bake.gridSpecFor(OfficeBakeLevel.mid).totalBytes);
      expect(bake.bestReadyAtOrBelow(OfficeBakeLevel.low), isNull);
      expect(bake.bestReadyAtOrBelow(OfficeBakeLevel.mid), OfficeBakeLevel.mid);
      expect(
        bake.bestReadyAtOrBelow(OfficeBakeLevel.high),
        OfficeBakeLevel.mid,
      );

      // Pump thêm không nướng thừa.
      await tester.pump();
      expect(rasterizeCount, 4);
    });

    testWidgets('ngân sách byte chặn mức cao và tôn trọng maxLevel', (
      tester,
    ) async {
      final scheme = buildAppTheme(
        seedColor: kDefaultThemeSeed,
        brightness: Brightness.dark,
      ).colorScheme;
      const worldSize = Size(1944, 912);
      final floor = _solidRectPicture(
        const Rect.fromLTWH(0, 0, 1944, 912),
        scheme.surfaceContainer,
      );
      final scene = _solidRectPicture(
        const Rect.fromLTWH(100, 100, 300, 200),
        scheme.secondary,
      );
      addTearDown(() {
        floor.dispose();
        scene.dispose();
      });

      // 20 MiB đủ cho low (~3.38 MiB) + mid (~13.53 MiB), chặn high (~54.1 MiB).
      final budgetBake = OfficeWorldBake(
        floor: floor,
        scene: scene,
        worldSize: worldSize,
        maxTotalBytes: 20 << 20,
      );
      addTearDown(budgetBake.dispose);

      budgetBake.request(OfficeBakeLevel.low);
      budgetBake.request(OfficeBakeLevel.mid);
      budgetBake.request(OfficeBakeLevel.high);

      for (var i = 0; i < 10; i++) {
        await tester.pump();
      }

      expect(budgetBake.isReady(OfficeBakeLevel.low), isTrue);
      expect(budgetBake.isReady(OfficeBakeLevel.mid), isTrue);
      expect(budgetBake.isReady(OfficeBakeLevel.high), isFalse);
      expect(budgetBake.bakedBytes, lessThanOrEqualTo(20 << 20));
      expect(
        budgetBake.bestReadyAtOrBelow(OfficeBakeLevel.high),
        OfficeBakeLevel.mid,
      );

      // Kiểm tra maxLevel chặn mức cao kể cả khi ngân sách dư dả.
      final cappedBake = OfficeWorldBake(
        floor: floor,
        scene: scene,
        worldSize: worldSize,
        maxTotalBytes: 128 << 20,
        maxLevel: OfficeBakeLevel.mid,
      );
      addTearDown(cappedBake.dispose);

      cappedBake.request(OfficeBakeLevel.high);
      for (var i = 0; i < 4; i++) {
        await tester.pump();
      }
      expect(cappedBake.isReady(OfficeBakeLevel.high), isFalse);
      expect(cappedBake.bakedBytes, 0);
    });

    testWidgets(
      'toImageSync ném lỗi => đánh dấu failed vĩnh viễn và lùi về vector không crash',
      (tester) async {
        final theme = buildAppTheme(
          seedColor: kDefaultThemeSeed,
          brightness: Brightness.dark,
        );
        final scheme = theme.colorScheme;
        final status = theme.extension<AppStatusColors>()!;
        final layout = OfficeLayout();
        final worldSize = Size(
          layout.screenBounds.width + _kScenePadding * 2,
          layout.screenBounds.height + _kScenePadding * 2,
        );
        final origin = Offset(
          -layout.screenBounds.left + _kScenePadding,
          -layout.screenBounds.top + _kScenePadding,
        );
        final vectorPainter = OfficeFloorPainter(
          layout: layout,
          origin: origin,
          scheme: scheme,
          status: status,
          isDark: true,
        );
        final sources = vectorPainter.bakeSources(worldSize);

        var attempts = 0;
        final failingBake = OfficeWorldBake(
          floor: sources.floor,
          scene: sources.scene,
          worldSize: sources.worldSize,
          rasterizer: (pic, w, h) {
            attempts++;
            if (attempts == 2) {
              throw StateError('giả lập lỗi raster GPU');
            }
            return pic.toImageSync(w, h);
          },
        );
        addTearDown(failingBake.dispose);

        failingBake.request(OfficeBakeLevel.low);
        await tester.pump(); // tile 1 thành công
        expect(failingBake.failed, isFalse);
        expect(failingBake.bakedBytes, greaterThan(0));

        await tester.pump(); // tile 2 ném lỗi
        expect(failingBake.failed, isTrue);
        expect(failingBake.bakedBytes, 0);
        expect(failingBake.isReady(OfficeBakeLevel.low), isFalse);
        expect(failingBake.bestReadyAtOrBelow(OfficeBakeLevel.high), isNull);

        // Yêu cầu lại sau khi failed phải bị bỏ qua, không crash.
        failingBake.request(OfficeBakeLevel.mid);
        await tester.pump();
        expect(attempts, 2);

        final recorder = ui.PictureRecorder();
        final probeCanvas = Canvas(recorder);
        expect(
          failingBake.paintFloor(probeCanvas, OfficeBakeLevel.low),
          isFalse,
        );
        expect(
          failingBake.paintScene(probeCanvas, OfficeBakeLevel.low),
          isFalse,
        );
        recorder.endRecording().dispose();

        // Painter có bake lỗi phải lùi về vẽ vector y hệt painter không có bake.
        final level = ValueNotifier<OfficeBakeLevel>(OfficeBakeLevel.mid);
        addTearDown(level.dispose);
        final fallbackPainter = OfficeFloorPainter(
          layout: layout,
          origin: origin,
          scheme: scheme,
          status: status,
          isDark: true,
          bake: failingBake,
          bakeLevel: level,
        );
        final vectorBytes = await _renderPainterToRgba(
          tester: tester,
          painter: vectorPainter,
          worldSize: worldSize,
          width: 320,
          height: 150,
        );
        final fallbackBytes = await _renderPainterToRgba(
          tester: tester,
          painter: fallbackPainter,
          worldSize: worldSize,
          width: 320,
          height: 150,
        );
        expect(fallbackBytes, equals(vectorBytes));
      },
    );

    testWidgets('dispose giải phóng toàn bộ ảnh và dừng nướng tiếp', (
      tester,
    ) async {
      final scheme = buildAppTheme(
        seedColor: kDefaultThemeSeed,
        brightness: Brightness.dark,
      ).colorScheme;
      const worldSize = Size(1944, 912);
      final floor = _solidRectPicture(
        const Rect.fromLTWH(0, 0, 1944, 912),
        scheme.surfaceContainer,
      );
      final scene = _solidRectPicture(
        const Rect.fromLTWH(20, 20, 200, 200),
        scheme.tertiary,
      );
      addTearDown(() {
        floor.dispose();
        scene.dispose();
      });

      var rasterizeCount = 0;
      final bake = OfficeWorldBake(
        floor: floor,
        scene: scene,
        worldSize: worldSize,
        rasterizer: (pic, w, h) {
          rasterizeCount++;
          return pic.toImageSync(w, h);
        },
      );

      bake.request(OfficeBakeLevel.low);
      bake.request(OfficeBakeLevel.mid);
      // 2 khung xong low + 1 khung đang nướng dở mid.
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(bake.isReady(OfficeBakeLevel.low), isTrue);
      expect(bake.bakedBytes, greaterThan(0));
      final callsBeforeDispose = rasterizeCount;

      bake.dispose();
      expect(bake.isDisposed, isTrue);
      expect(bake.bakedBytes, 0);
      expect(bake.isReady(OfficeBakeLevel.low), isFalse);
      expect(bake.bestReadyAtOrBelow(OfficeBakeLevel.high), isNull);

      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      expect(bake.paintFloor(canvas, OfficeBakeLevel.low), isFalse);
      expect(bake.paintScene(canvas, OfficeBakeLevel.low), isFalse);
      recorder.endRecording().dispose();

      // Pump sau khi dispose không gọi rasterizer và không crash.
      await tester.pump();
      await tester.pump();
      expect(rasterizeCount, callsBeforeDispose);

      // Gọi dispose lặp lại an toàn.
      bake.dispose();
    });
  });

  group('OfficeFloorPainter — so sánh pixel & thứ tự lớp', () {
    testWidgets(
      'bitmap mức mid khớp sát vector ở 960x450 (lệch trung bình <= 6/255)',
      (tester) async {
        final theme = buildAppTheme(
          seedColor: kDefaultThemeSeed,
          brightness: Brightness.dark,
        );
        final scheme = theme.colorScheme;
        final status = theme.extension<AppStatusColors>()!;
        final layout = OfficeLayout();
        final worldSize = Size(
          layout.screenBounds.width + _kScenePadding * 2,
          layout.screenBounds.height + _kScenePadding * 2,
        );
        final origin = Offset(
          -layout.screenBounds.left + _kScenePadding,
          -layout.screenBounds.top + _kScenePadding,
        );
        const labels = <OfficeZone, String>{
          OfficeZone.managerRoom: 'Trưởng phòng',
          OfficeZone.codingFloor: 'Khu lập trình',
          OfficeZone.qcRoom: 'Phòng QC',
          OfficeZone.docsRoom: 'Tài liệu · 3 xong',
          OfficeZone.lobby: 'Sảnh chờ · 2 chờ',
        };

        final vectorPainter = OfficeFloorPainter(
          layout: layout,
          origin: origin,
          scheme: scheme,
          status: status,
          isDark: true,
          highlightedZone: OfficeZone.codingFloor,
          zoneLabels: labels,
        );
        final sources = vectorPainter.bakeSources(worldSize);
        final bake = OfficeWorldBake(
          floor: sources.floor,
          scene: sources.scene,
          worldSize: sources.worldSize,
        );
        final bakeLevel = ValueNotifier<OfficeBakeLevel>(OfficeBakeLevel.mid);
        addTearDown(() {
          bake.dispose();
          bakeLevel.dispose();
        });

        bake.request(OfficeBakeLevel.mid);
        for (var i = 0; i < 6 && !bake.isReady(OfficeBakeLevel.mid); i++) {
          await tester.pump();
        }
        expect(bake.isReady(OfficeBakeLevel.mid), isTrue);

        final bakedPainter = OfficeFloorPainter(
          layout: layout,
          origin: origin,
          scheme: scheme,
          status: status,
          isDark: true,
          highlightedZone: OfficeZone.codingFloor,
          zoneLabels: labels,
          bake: bake,
          bakeLevel: bakeLevel,
        );

        final vectorRgba = await _renderPainterToRgba(
          tester: tester,
          painter: vectorPainter,
          worldSize: worldSize,
          width: 960,
          height: 450,
        );
        final bakedRgba = await _renderPainterToRgba(
          tester: tester,
          painter: bakedPainter,
          worldSize: worldSize,
          width: 960,
          height: 450,
        );

        expect(bakedRgba.length, vectorRgba.length);
        var totalAbsDiff = 0;
        for (var i = 0; i < vectorRgba.length; i++) {
          totalAbsDiff += (vectorRgba[i] - bakedRgba[i]).abs();
        }
        final meanChannelDiff = totalAbsDiff / vectorRgba.length;
        expect(
          meanChannelDiff,
          lessThanOrEqualTo(6.0),
          reason:
              'Độ lệch trung bình mỗi kênh phải <= 6/255 (thực tế: $meanChannelDiff)',
        );
      },
    );

    testWidgets(
      'thứ tự lớp giữ nguyên: lớp động (nhãn/highlight) nằm trên floor và dưới scene',
      (tester) async {
        final scheme = buildAppTheme(
          seedColor: kDefaultThemeSeed,
          brightness: Brightness.dark,
        ).colorScheme;
        const size = Size(160, 80);

        // floor phủ kín cả khung bằng màu surfaceContainer;
        // scene chỉ phủ nửa phải (x >= 80) bằng màu error, nửa trái trong suốt.
        final floor = _solidRectPicture(
          const Rect.fromLTWH(0, 0, 160, 80),
          scheme.surfaceContainer,
        );
        final scene = _solidRectPicture(
          const Rect.fromLTWH(80, 0, 80, 80),
          scheme.error,
        );
        addTearDown(() {
          floor.dispose();
          scene.dispose();
        });

        final bake = OfficeWorldBake(
          floor: floor,
          scene: scene,
          worldSize: size,
        );
        addTearDown(bake.dispose);

        bake.request(OfficeBakeLevel.mid);
        await tester.pump();
        await tester.pump();
        expect(bake.isReady(OfficeBakeLevel.mid), isTrue);

        // Vẽ đúng thứ tự: floor -> lớp nhãn/highlight (primary) -> scene.
        final recorder = ui.PictureRecorder();
        final canvas = Canvas(recorder, const Rect.fromLTWH(0, 0, 160, 80));
        expect(bake.paintFloor(canvas, OfficeBakeLevel.mid), isTrue);
        canvas.drawRect(
          const Rect.fromLTWH(0, 0, 160, 80),
          Paint()..color = scheme.primary,
        );
        expect(bake.paintScene(canvas, OfficeBakeLevel.mid), isTrue);
        final picture = recorder.endRecording();
        final image = picture.toImageSync(160, 80);
        picture.dispose();
        late Uint8List rgba;
        try {
          final data = await tester.runAsync(
            () => image.toByteData(format: ui.ImageByteFormat.rawRgba),
          );
          rgba = data!.buffer.asUint8List();
        } finally {
          image.dispose();
        }

        Color pixelAt(int x, int y) {
          final offset = (y * 160 + x) * 4;
          return Color.fromARGB(
            rgba[offset + 3],
            rgba[offset],
            rgba[offset + 1],
            rgba[offset + 2],
          );
        }

        // Nửa trái: scene trong suốt => thấy lớp giữa (primary) đè lên floor.
        expect(pixelAt(40, 40), equals(scheme.primary));
        // Nửa phải: scene đục => scene (error) đè lên lớp giữa.
        expect(pixelAt(120, 40), equals(scheme.error));
      },
    );

    test('shouldRepaint phát hiện thay đổi bake và bakeLevel', () {
      TestWidgetsFlutterBinding.ensureInitialized();
      final theme = buildAppTheme(
        seedColor: kDefaultThemeSeed,
        brightness: Brightness.dark,
      );
      final scheme = theme.colorScheme;
      final status = theme.extension<AppStatusColors>()!;
      final layout = OfficeLayout();
      final origin = Offset(
        -layout.screenBounds.left + _kScenePadding,
        -layout.screenBounds.top + _kScenePadding,
      );
      final worldSize = Size(
        layout.screenBounds.width + _kScenePadding * 2,
        layout.screenBounds.height + _kScenePadding * 2,
      );
      final base = OfficeFloorPainter(
        layout: layout,
        origin: origin,
        scheme: scheme,
        status: status,
        isDark: true,
      );
      final sources = base.bakeSources(worldSize);
      final bakeA = OfficeWorldBake(
        floor: sources.floor,
        scene: sources.scene,
        worldSize: sources.worldSize,
      );
      final bakeB = OfficeWorldBake(
        floor: sources.floor,
        scene: sources.scene,
        worldSize: sources.worldSize,
      );
      final levelA = ValueNotifier<OfficeBakeLevel>(OfficeBakeLevel.low);
      final levelB = ValueNotifier<OfficeBakeLevel>(OfficeBakeLevel.mid);
      addTearDown(() {
        bakeA.dispose();
        bakeB.dispose();
        levelA.dispose();
        levelB.dispose();
      });

      final p1 = OfficeFloorPainter(
        layout: layout,
        origin: origin,
        scheme: scheme,
        status: status,
        isDark: true,
        bake: bakeA,
        bakeLevel: levelA,
      );
      final p1Same = OfficeFloorPainter(
        layout: layout,
        origin: origin,
        scheme: scheme,
        status: status,
        isDark: true,
        bake: bakeA,
        bakeLevel: levelA,
      );
      final pDiffBake = OfficeFloorPainter(
        layout: layout,
        origin: origin,
        scheme: scheme,
        status: status,
        isDark: true,
        bake: bakeB,
        bakeLevel: levelA,
      );
      final pDiffLevel = OfficeFloorPainter(
        layout: layout,
        origin: origin,
        scheme: scheme,
        status: status,
        isDark: true,
        bake: bakeA,
        bakeLevel: levelB,
      );

      expect(p1Same.shouldRepaint(p1), isFalse);
      expect(pDiffBake.shouldRepaint(p1), isTrue);
      expect(pDiffLevel.shouldRepaint(p1), isTrue);
    });
  });

  group('OfficeMapView — tích hợp nướng nền & vòng đời', () {
    Future<OfficeFloorPainter> pumpUntilBakeReady(
      WidgetTester tester, {
      int maxFrames = 40,
      bool waitLow = false,
      bool waitMid = false,
    }) async {
      OfficeFloorPainter currentPainter() =>
          tester
                  .widget<CustomPaint>(
                    find.byKey(const ValueKey('office-floor-paint')),
                  )
                  .painter!
              as OfficeFloorPainter;

      var painter = currentPainter();
      for (var i = 0; i < maxFrames; i++) {
        final bake = painter.bake;
        final done =
            bake != null &&
            (!waitLow || bake.isReady(OfficeBakeLevel.low)) &&
            (!waitMid || bake.isReady(OfficeBakeLevel.mid));
        if (done) return painter;
        await tester.pump();
        painter = currentPainter();
      }
      return painter;
    }

    for (final viewport in const [Size(1280, 800), Size(360, 640)]) {
      final dim = '${viewport.width.toInt()}x${viewport.height.toInt()}';
      testWidgets(
        'hiển thị ở $dim không lỗi, không overflow và nướng low/mid',
        (tester) async {
          tester.view.physicalSize = viewport;
          tester.view.devicePixelRatio = 1.0;
          addTearDown(() {
            OfficeFloorPainter.clearCacheForTest();
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });

          await tester.pumpWidget(
            _wrapView(
              size: viewport,
              disableAnimations: true,
              child: OfficeMapView(scene: _sampleScene(), onTaskTap: (_) {}),
            ),
          );

          final painter = await pumpUntilBakeReady(
            tester,
            waitLow: true,
            waitMid: true,
          );
          final bake = painter.bake;
          expect(bake, isNotNull);

          expect(bake!.isReady(OfficeBakeLevel.low), isTrue);
          expect(bake.isReady(OfficeBakeLevel.mid), isTrue);
          // high chỉ nướng khi người dùng thực sự phóng vào.
          expect(bake.isReady(OfficeBakeLevel.high), isFalse);
          expect(tester.takeException(), isNull);
        },
      );
    }

    testWidgets(
      'mở lần đầu không chặn UI, dựng cache chia khung và đổi theme / unmount giữa lúc chờ an toàn',
      (tester) async {
        const viewport = Size(1280, 800);
        tester.view.physicalSize = viewport;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          OfficeFloorPainter.clearCacheForTest();
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        OfficeFloorPainter currentPainter() =>
            tester
                    .widget<CustomPaint>(
                      find.byKey(const ValueKey('office-floor-paint')),
                    )
                    .painter!
                as OfficeFloorPainter;

        // 1. Cache rỗng: khung đầu tiên bake == null và không ném lỗi.
        OfficeFloorPainter.clearCacheForTest();
        await tester.pumpWidget(
          _wrapView(
            size: viewport,
            brightness: Brightness.dark,
            disableAnimations: true,
            child: OfficeMapView(scene: _sampleScene(), onTaskTap: (_) {}),
          ),
        );
        expect(currentPainter().bake, isNull);
        expect(tester.takeException(), isNull);

        // Chờ dựng cache chia khung hoàn tất => bake != null và nướng xong mức low.
        final readyPainter = await pumpUntilBakeReady(tester);
        expect(readyPainter.bake, isNotNull);
        final lowReadyPainter = await pumpUntilBakeReady(tester, waitLow: true);
        expect(lowReadyPainter.bake!.isReady(OfficeBakeLevel.low), isTrue);
        expect(tester.takeException(), isNull);

        // 2. Đổi theme giữa lúc đang chờ dựng cache dark => hủy chờ cũ an toàn, sang light không lỗi.
        await tester.pumpWidget(const SizedBox.shrink());
        OfficeFloorPainter.clearCacheForTest();
        await tester.pumpWidget(
          _wrapView(
            size: viewport,
            brightness: Brightness.dark,
            disableAnimations: true,
            child: OfficeMapView(scene: _sampleScene(), onTaskTap: (_) {}),
          ),
        );
        expect(currentPainter().bake, isNull);
        await tester.pump();
        await tester.pump();
        expect(currentPainter().bake, isNull);
        expect(OfficeFloorPainter.isColdBuildInProgress, isTrue);

        await tester.pumpWidget(
          _wrapView(
            size: viewport,
            brightness: Brightness.light,
            disableAnimations: true,
            child: OfficeMapView(scene: _sampleScene(), onTaskTap: (_) {}),
          ),
        );
        await tester.pump(const Duration(seconds: 1));
        final lightPainter = await pumpUntilBakeReady(tester, waitLow: true);
        expect(lightPainter.bake, isNotNull);
        expect(lightPainter.bake!.isReady(OfficeBakeLevel.low), isTrue);
        expect(tester.takeException(), isNull);

        // 3. Unmount khi đang chờ dựng cache => gỡ listener sạch, không lỗi khi callback chạy nốt.
        await tester.pumpWidget(const SizedBox.shrink());
        OfficeFloorPainter.clearCacheForTest();
        await tester.pumpWidget(
          _wrapView(
            size: viewport,
            brightness: Brightness.dark,
            disableAnimations: true,
            child: OfficeMapView(scene: _sampleScene(), onTaskTap: (_) {}),
          ),
        );
        expect(currentPainter().bake, isNull);
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 12; i++) {
          await tester.pump();
        }
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'tạo lại bake và dispose cái cũ khi đổi theme / highContrast, dispose khi unmount',
      (tester) async {
        const viewport = Size(1280, 800);
        tester.view.physicalSize = viewport;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          OfficeFloorPainter.clearCacheForTest();
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(
          _wrapView(
            size: viewport,
            brightness: Brightness.dark,
            highContrast: false,
            disableAnimations: true,
            child: OfficeMapView(scene: _sampleScene(), onTaskTap: (_) {}),
          ),
        );
        final darkPainter = await pumpUntilBakeReady(tester, waitLow: true);
        final darkBake = darkPainter.bake!;
        expect(darkBake.isReady(OfficeBakeLevel.low), isTrue);

        // Đổi theme dark -> light: tạo bake mới, dispose bake cũ.
        await tester.pumpWidget(
          _wrapView(
            size: viewport,
            brightness: Brightness.light,
            highContrast: false,
            disableAnimations: true,
            child: OfficeMapView(scene: _sampleScene(), onTaskTap: (_) {}),
          ),
        );
        // MaterialApp chuyển theme có hoạt cảnh: chờ xong rồi chờ dựng cache mới.
        await tester.pump(const Duration(seconds: 1));
        final lightPainter = await pumpUntilBakeReady(tester);
        final lightBake = lightPainter.bake!;
        expect(identical(lightBake, darkBake), isFalse);
        expect(darkBake.isDisposed, isTrue);
        expect(darkBake.bakedBytes, 0);

        // Đổi độ tương phản cao: tạo bake mới, dispose bake light cũ.
        await tester.pumpWidget(
          _wrapView(
            size: viewport,
            brightness: Brightness.light,
            highContrast: true,
            disableAnimations: true,
            child: OfficeMapView(scene: _sampleScene(), onTaskTap: (_) {}),
          ),
        );
        await tester.pump(const Duration(seconds: 1));
        final hcPainter = await pumpUntilBakeReady(tester);
        final hcBake = hcPainter.bake!;
        expect(identical(hcBake, lightBake), isFalse);
        expect(lightBake.isDisposed, isTrue);

        // Unmount view: bake hiện tại phải được dispose sạch.
        await tester.pumpWidget(const SizedBox.shrink());
        expect(hcBake.isDisposed, isTrue);
        expect(hcBake.bakedBytes, 0);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'không đổi mức trong lúc đang tương tác khi mức hiện tại đã sẵn sàng, đổi mức khi kết thúc',
      (tester) async {
        const viewport = Size(1280, 800);
        tester.view.physicalSize = viewport;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          OfficeFloorPainter.clearCacheForTest();
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(
          _wrapView(
            size: viewport,
            disableAnimations: true,
            child: OfficeMapView(scene: _sampleScene(), onTaskTap: (_) {}),
          ),
        );
        final painter = await pumpUntilBakeReady(
          tester,
          waitLow: true,
          waitMid: true,
        );

        final viewer = tester.widget<InteractiveViewer>(
          find.byKey(const ValueKey('office-map-interactive-viewer')),
        );
        final bakeLevel = painter.bakeLevel!;
        expect(painter.bake!.isReady(bakeLevel.value), isTrue);
        // Vừa khít khung nhìn ~0.6x: dùng bản nướng 1.0x (không phóng to ảnh).
        expect(bakeLevel.value, OfficeBakeLevel.mid);

        // Giả lập người dùng bắt đầu phóng tới 1.2x trong onInteractionUpdate.
        viewer.onInteractionStart!(ScaleStartDetails());
        viewer.transformationController!.value = Matrix4.diagonal3Values(
          1.2,
          1.2,
          1.2,
        );
        viewer.onInteractionUpdate!(ScaleUpdateDetails(scale: 1.2));
        // Đang kéo/phóng và mức mid đã sẵn sàng => không đổi mức giữa chừng.
        expect(bakeLevel.value, OfficeBakeLevel.mid);

        // Kết thúc tương tác => đổi mức lên high (1.2x cần bản nướng 2.0x).
        viewer.onInteractionEnd!(ScaleEndDetails());
        expect(bakeLevel.value, OfficeBakeLevel.high);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
