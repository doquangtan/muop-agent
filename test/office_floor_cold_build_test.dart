import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/presentation/office_floor_painter.dart';
import 'package:muop_agent/features/office_map/presentation/office_layout.dart';
import 'package:muop_agent/features/office_map/presentation/office_world_bake.dart';

const double _kScenePadding = 76.0;

const Map<OfficeZone, String> _kSampleLabels = <OfficeZone, String>{
  OfficeZone.managerRoom: 'Trưởng phòng',
  OfficeZone.codingFloor: 'Khu lập trình',
  OfficeZone.qcRoom: 'Phòng QC',
  OfficeZone.docsRoom: 'Tài liệu · 3 xong',
  OfficeZone.lobby: 'Sảnh chờ · 2 chờ',
};

({
  OfficeLayout layout,
  Offset origin,
  Size worldSize,
  ColorScheme scheme,
  AppStatusColors status,
})
_buildFixture({Brightness brightness = Brightness.dark}) {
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

double _meanChannelDiff(Uint8List a, Uint8List b) {
  expect(a.length, b.length);
  var total = 0;
  for (var i = 0; i < a.length; i++) {
    total += (a[i] - b[i]).abs();
  }
  return total / a.length;
}

bool _hasNonTransparentPixel(Uint8List rgba) {
  for (var i = 3; i < rgba.length; i += 4) {
    if (rgba[i] > 0) return true;
  }
  return false;
}

void main() {
  setUp(OfficeFloorPainter.clearCacheForTest);
  tearDown(OfficeFloorPainter.clearCacheForTest);

  testWidgets(
    'lần paint đầu chỉ vẽ nền tạm rẻ, không dựng đầy đủ và không ném lỗi',
    (tester) async {
      final f = _buildFixture();
      final syncPainter = OfficeFloorPainter(
        layout: f.layout,
        origin: f.origin,
        scheme: f.scheme,
        status: f.status,
        isDark: true,
        highlightedZone: OfficeZone.codingFloor,
        zoneLabels: _kSampleLabels,
        syncBuildForTest: true,
      );
      final syncRgba = await _renderPainterToRgba(
        tester: tester,
        painter: syncPainter,
        worldSize: f.worldSize,
        width: 480,
        height: 225,
      );

      OfficeFloorPainter.clearCacheForTest();

      final coldPainter = OfficeFloorPainter(
        layout: f.layout,
        origin: f.origin,
        scheme: f.scheme,
        status: f.status,
        isDark: true,
        highlightedZone: OfficeZone.codingFloor,
        zoneLabels: _kSampleLabels,
      );
      expect(coldPainter.isCacheReady, isFalse);
      expect(coldPainter.bakeSourcesIfReady(f.worldSize), isNull);

      final firstFrameRgba = await _renderPainterToRgba(
        tester: tester,
        painter: coldPainter,
        worldSize: f.worldSize,
        width: 480,
        height: 225,
      );

      expect(tester.takeException(), isNull);
      expect(coldPainter.isCacheReady, isFalse);
      expect(OfficeFloorPainter.isColdBuildInProgress, isTrue);
      expect(OfficeFloorPainter.activeBuildCompletedStepsForTest, 0);
      expect(coldPainter.bakeSourcesIfReady(f.worldSize), isNull);
      expect(_hasNonTransparentPixel(firstFrameRgba), isTrue);
      // Lần vẽ đầu chưa có nội thất/tường/chất liệu sàn nên phải khác bản đầy đủ.
      expect(_meanChannelDiff(firstFrameRgba, syncRgba), greaterThan(2.0));

      // Huỷ lượt dựng đang dở để không còn callback khung nào treo khi test kết thúc.
      OfficeFloorPainter.clearCacheForTest();
    },
  );

  testWidgets(
    'mỗi bước dựng cache chạy trên một khung riêng (>= 3 khung) và xuất được cho OfficeWorldBake',
    (tester) async {
      final f = _buildFixture();
      final painter = OfficeFloorPainter(
        layout: f.layout,
        origin: f.origin,
        scheme: f.scheme,
        status: f.status,
        isDark: true,
        zoneLabels: _kSampleLabels,
      );

      var notifyCount = 0;
      void onProgress() => notifyCount++;
      OfficeFloorPainter.coldBuildProgress.addListener(onProgress);
      addTearDown(
        () => OfficeFloorPainter.coldBuildProgress.removeListener(onProgress),
      );

      // Kích hoạt dựng cache nền lần đầu.
      await _renderPainterToRgba(
        tester: tester,
        painter: painter,
        worldSize: f.worldSize,
        width: 320,
        height: 150,
      );
      expect(notifyCount, 0);
      expect(painter.bakeSourcesIfReady(f.worldSize), isNull);

      var frames = 0;
      while (!painter.isCacheReady && frames < 24) {
        final beforeNotify = notifyCount;
        await tester.pump();
        frames++;
        // Mỗi khung hình chỉ hoàn tất đúng một bước nhỏ.
        expect(notifyCount - beforeNotify, 1);
      }

      expect(frames, greaterThanOrEqualTo(3));
      expect(painter.isCacheReady, isTrue);
      expect(OfficeFloorPainter.isColdBuildInProgress, isFalse);

      // Cache xong phải cấp được Picture cho OfficeWorldBake nướng bitmap.
      final sources = painter.bakeSourcesIfReady(f.worldSize);
      expect(sources, isNotNull);
      final bake = OfficeWorldBake(
        floor: sources!.floor,
        scene: sources.scene,
        worldSize: sources.worldSize,
      );
      addTearDown(bake.dispose);
      bake.request(OfficeBakeLevel.low);
      for (var i = 0; i < 6 && !bake.isReady(OfficeBakeLevel.low); i++) {
        await tester.pump();
      }
      expect(bake.isReady(OfficeBakeLevel.low), isTrue);

      // Cache đã có sẵn: vẽ lại bằng instance mới cùng khóa không khởi chạy dựng lại.
      final warmNotifyBefore = notifyCount;
      final warmPainter = OfficeFloorPainter(
        layout: f.layout,
        origin: f.origin,
        scheme: f.scheme,
        status: f.status,
        isDark: true,
        zoneLabels: _kSampleLabels,
      );
      expect(warmPainter.isCacheReady, isTrue);
      await _renderPainterToRgba(
        tester: tester,
        painter: warmPainter,
        worldSize: f.worldSize,
        width: 320,
        height: 150,
      );
      expect(OfficeFloorPainter.isColdBuildInProgress, isFalse);
      expect(notifyCount, warmNotifyBefore);
      expect(tester.takeException(), isNull);
    },
  );

  for (final highContrast in const [false, true]) {
    final modeLabel = highContrast ? 'highContrast' : 'tiêu chuẩn';
    testWidgets(
      'sau khi pump xong nền đầy đủ ($modeLabel) khớp bản đồng bộ (<= 2/255) và giữ nguyên thứ tự lớp',
      (tester) async {
        final f = _buildFixture();
        final syncPainter = OfficeFloorPainter(
          layout: f.layout,
          origin: f.origin,
          scheme: f.scheme,
          status: f.status,
          isDark: true,
          highContrast: highContrast,
          highlightedZone: OfficeZone.codingFloor,
          zoneLabels: _kSampleLabels,
          syncBuildForTest: true,
        );
        final syncRgba = await _renderPainterToRgba(
          tester: tester,
          painter: syncPainter,
          worldSize: f.worldSize,
          width: 960,
          height: 450,
        );

        OfficeFloorPainter.clearCacheForTest();

        final coldPainter = OfficeFloorPainter(
          layout: f.layout,
          origin: f.origin,
          scheme: f.scheme,
          status: f.status,
          isDark: true,
          highContrast: highContrast,
          highlightedZone: OfficeZone.codingFloor,
          zoneLabels: _kSampleLabels,
        );
        // Lần đầu chỉ vẽ nền tạm và lên lịch bước 0.
        final step0Rgba = await _renderPainterToRgba(
          tester: tester,
          painter: coldPainter,
          worldSize: f.worldSize,
          width: 960,
          height: 450,
        );
        expect(_hasNonTransparentPixel(step0Rgba), isTrue);

        var frames = 0;
        var prevSteps = 0;
        while (!coldPainter.isCacheReady && frames < 24) {
          await tester.pump();
          frames++;
          if (!coldPainter.isCacheReady) {
            final currSteps =
                OfficeFloorPainter.activeBuildCompletedStepsForTest;
            expect(currSteps, greaterThan(prevSteps));
            prevSteps = currSteps;
            // Mỗi khung nâng dần vẫn vẽ an toàn, không lỗi.
            await _renderPainterToRgba(
              tester: tester,
              painter: coldPainter,
              worldSize: f.worldSize,
              width: 320,
              height: 150,
            );
          }
        }

        expect(frames, greaterThanOrEqualTo(3));
        expect(coldPainter.isCacheReady, isTrue);

        final coldRgba = await _renderPainterToRgba(
          tester: tester,
          painter: coldPainter,
          worldSize: f.worldSize,
          width: 960,
          height: 450,
        );
        final diff = _meanChannelDiff(coldRgba, syncRgba);
        expect(
          diff,
          lessThanOrEqualTo(2.0),
          reason:
              'Độ lệch trung bình ($modeLabel) phải <= 2/255 (thực tế: $diff)',
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'đổi theme giữa chừng hủy tiến độ cũ an toàn, không lỗi và không để kết quả cũ đè kết quả mới',
    (tester) async {
      final dark = _buildFixture(brightness: Brightness.dark);
      final light = _buildFixture(brightness: Brightness.light);

      // Chụp ảnh chuẩn theme sáng để đối chiếu sau khi đổi giữa chừng.
      final lightSyncPainter = OfficeFloorPainter(
        layout: light.layout,
        origin: light.origin,
        scheme: light.scheme,
        status: light.status,
        isDark: false,
        zoneLabels: _kSampleLabels,
        syncBuildForTest: true,
      );
      final lightSyncRgba = await _renderPainterToRgba(
        tester: tester,
        painter: lightSyncPainter,
        worldSize: light.worldSize,
        width: 480,
        height: 225,
      );

      OfficeFloorPainter.clearCacheForTest();

      final darkPainter = OfficeFloorPainter(
        layout: dark.layout,
        origin: dark.origin,
        scheme: dark.scheme,
        status: dark.status,
        isDark: true,
        zoneLabels: _kSampleLabels,
      );
      final lightPainter = OfficeFloorPainter(
        layout: light.layout,
        origin: light.origin,
        scheme: light.scheme,
        status: light.status,
        isDark: false,
        zoneLabels: _kSampleLabels,
      );

      // Bắt đầu dựng theme tối rồi dừng giữa chừng (sau khi đã ghi hình học và floorBase).
      await tester.pumpWidget(
        MaterialApp(
          home: SizedBox(
            width: dark.worldSize.width,
            height: dark.worldSize.height,
            child: CustomPaint(
              key: const ValueKey('cold-floor'),
              size: dark.worldSize,
              painter: darkPainter,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(darkPainter.isCacheReady, isFalse);
      expect(OfficeFloorPainter.isColdBuildInProgress, isTrue);

      // Đổi sang theme sáng khi theme tối vẫn đang dựng dở.
      await tester.pumpWidget(
        MaterialApp(
          home: SizedBox(
            width: light.worldSize.width,
            height: light.worldSize.height,
            child: CustomPaint(
              key: const ValueKey('cold-floor'),
              size: light.worldSize,
              painter: lightPainter,
            ),
          ),
        ),
      );
      expect(darkPainter.isCacheReady, isFalse);
      expect(lightPainter.isCacheReady, isFalse);
      expect(OfficeFloorPainter.isColdBuildInProgress, isTrue);

      var frames = 0;
      while (!lightPainter.isCacheReady && frames < 24) {
        await tester.pump();
        frames++;
      }
      expect(lightPainter.isCacheReady, isTrue);
      expect(darkPainter.isCacheReady, isFalse);

      // Pump thêm vài khung để chắc chắn không còn callback cũ chạy đè.
      for (var i = 0; i < 4; i++) {
        await tester.pump();
      }
      expect(darkPainter.isCacheReady, isFalse);
      expect(lightPainter.isCacheReady, isTrue);
      expect(OfficeFloorPainter.isColdBuildInProgress, isFalse);

      final lightColdRgba = await _renderPainterToRgba(
        tester: tester,
        painter: lightPainter,
        worldSize: light.worldSize,
        width: 480,
        height: 225,
      );
      expect(
        _meanChannelDiff(lightColdRgba, lightSyncRgba),
        lessThanOrEqualTo(2.0),
      );
      expect(tester.takeException(), isNull);
    },
  );
}
