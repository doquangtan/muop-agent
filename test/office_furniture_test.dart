import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/office_map/presentation/furniture/office_furniture_kind.dart';
import 'package:muop_agent/features/office_map/presentation/furniture/office_furniture_painter.dart';
import 'package:muop_agent/features/office_map/presentation/furniture/office_iso_primitives.dart';
import 'package:muop_agent/features/office_map/presentation/furniture/office_palette.dart';
import 'package:muop_agent/features/office_map/presentation/office_layout.dart';

OfficePalette _buildPalette({required bool isDark, bool highContrast = false}) {
  final theme = buildAppTheme(
    seedColor: kDefaultThemeSeed,
    brightness: isDark ? Brightness.dark : Brightness.light,
  );
  final status = isDark ? AppStatusColors.dark : AppStatusColors.light;
  return OfficePalette(
    scheme: theme.colorScheme,
    status: status,
    isDark: isDark,
    highContrast: highContrast,
  );
}

Rect _projectedFootprintBounds(
  OfficeFurniture item,
  IsoProject project, {
  double minZ = 0.0,
  double maxZ = 1.6,
}) {
  final fp = item.footprint;
  final points = [
    for (final x in [fp.left, fp.right])
      for (final y in [fp.top, fp.bottom])
        for (final z in [minZ, maxZ]) project(x, y, z),
  ];
  var minX = points.first.dx;
  var maxX = points.first.dx;
  var minY = points.first.dy;
  var maxY = points.first.dy;
  for (final p in points.skip(1)) {
    minX = math.min(minX, p.dx);
    maxX = math.max(maxX, p.dx);
    minY = math.min(minY, p.dy);
    maxY = math.max(maxY, p.dy);
  }
  return Rect.fromLTRB(minX, minY, maxX, maxY);
}

Future<({Uint8List bytes, int width, int height, Rect allowedInImage})>
_renderFurniture({
  required OfficeFurniture item,
  required OfficePalette palette,
  double tileWidth = 36,
  int padding = 20,
  double minZ = 0.0,
  double maxZ = 1.6,
}) async {
  final projection = OfficeProjection(tileWidth: tileWidth);
  final rawBounds = _projectedFootprintBounds(
    item,
    projection.toScreen,
    minZ: minZ,
    maxZ: maxZ,
  );
  final offsetX = -rawBounds.left + padding;
  final offsetY = -rawBounds.top + padding;
  final imgW = (rawBounds.width + padding * 2).ceil();
  final imgH = (rawBounds.height + padding * 2).ceil();

  Offset shiftedProject(double gx, double gy, [double gz = 0]) =>
      projection.toScreen(gx, gy, gz) + Offset(offsetX, offsetY);

  final kit = OfficeFurniturePainterKit(
    project: shiftedProject,
    palette: palette,
  );

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  final beforeSaveCount = canvas.getSaveCount();
  kit.paint(canvas, item);
  expect(
    canvas.getSaveCount(),
    beforeSaveCount,
    reason: 'paint không được làm lệch save/restore cho ${item.kind}',
  );

  final picture = recorder.endRecording();
  final image = await picture.toImage(imgW, imgH);
  final byteData = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  image.dispose();
  picture.dispose();

  return (
    bytes: byteData!.buffer.asUint8List(),
    width: imgW,
    height: imgH,
    allowedInImage: rawBounds.shift(Offset(offsetX, offsetY)),
  );
}

void main() {
  group('OfficePalette', () {
    test('isDark true/false và highContrast sinh bảng màu khác nhau và không trùng nền', () {
      final dark = _buildPalette(isDark: true);
      final light = _buildPalette(isDark: false);
      final darkHc = _buildPalette(isDark: true, highContrast: true);
      final lightHc = _buildPalette(isDark: false, highContrast: true);

      // Các chế độ phải cho màu khác nhau rõ rệt.
      expect(dark.woodLight, isNot(equals(light.woodLight)));
      expect(dark.metalLight, isNot(equals(light.metalLight)));
      expect(dark.plasticLight, isNot(equals(light.plasticLight)));
      expect(dark.coffeeBody, isNot(equals(light.coffeeBody)));
      expect(dark.coffeeLiquid, isNot(equals(light.coffeeLiquid)));
      expect(dark.tvScreenBase, isNot(equals(light.tvScreenBase)));
      expect(dark.tvScreenWarm, isNot(equals(light.tvScreenWarm)));
      expect(dark.tvScreenCool, isNot(equals(light.tvScreenCool)));
      expect(dark.rugs.first, isNot(equals(light.rugs.first)));
      expect(dark.outline, isNot(equals(light.outline)));

      expect(dark.outline, isNot(equals(darkHc.outline)));
      expect(light.outline, isNot(equals(lightHc.outline)));
      expect(darkHc.outlineWidth, greaterThan(dark.outlineWidth));
      expect(lightHc.outlineWidth, greaterThan(light.outlineWidth));
      expect(dark.woodLight, isNot(equals(darkHc.woodLight)));

      // Không màu vật liệu nào được trùng màu nền ở mọi chế độ.
      for (final p in [dark, light, darkHc, lightHc]) {
        final materials = [
          p.woodLight,
          p.woodWarm,
          p.woodDark,
          p.metalLight,
          p.metalDark,
          p.plasticLight,
          p.plasticGray,
          ...p.fabrics,
          ...p.foliage,
          p.terracotta,
          p.soil,
          p.coffeeBody,
          ...p.rugs,
          p.entranceMat,
        ];
        for (final m in materials) {
          expect(m.top, isNot(equals(p.background)));
          expect(m.left, isNot(equals(p.background)));
          expect(m.right, isNot(equals(p.background)));
          // Kiểm tra nguồn sáng cố định trên-trái: top sáng hơn left, left sáng hơn right.
          final lTop = HSLColor.fromColor(m.top).lightness;
          final lLeft = HSLColor.fromColor(m.left).lightness;
          final lRight = HSLColor.fromColor(m.right).lightness;
          expect(lTop, greaterThan(lLeft));
          expect(lLeft, greaterThan(lRight));
        }
        expect(p.glassFill, isNot(equals(p.background)));
        expect(p.screenGlow, isNot(equals(p.background)));
        expect(p.tvScreenBase, isNot(equals(p.background)));
        expect(p.tvScreenWarm, isNot(equals(p.background)));
        expect(p.tvScreenCool, isNot(equals(p.background)));
        expect(p.coffeeLiquid, isNot(equals(p.background)));
        expect(p.paper, isNot(equals(p.background)));
        expect(p.bookSpines.length, inInclusiveRange(6, 8));
      }
    });

    test('highContrast không dùng alpha < 1 cho toàn bộ màu thân đồ vật', () {
      for (final isDark in [true, false]) {
        final hc = _buildPalette(isDark: isDark, highContrast: true);
        final bodyColors = <Color>[
          hc.woodLight.top,
          hc.woodLight.left,
          hc.woodLight.right,
          hc.woodWarm.top,
          hc.woodWarm.left,
          hc.woodWarm.right,
          hc.woodDark.top,
          hc.woodDark.left,
          hc.woodDark.right,
          hc.metalLight.top,
          hc.metalLight.left,
          hc.metalLight.right,
          hc.metalDark.top,
          hc.metalDark.left,
          hc.metalDark.right,
          hc.plasticLight.top,
          hc.plasticLight.left,
          hc.plasticLight.right,
          hc.plasticGray.top,
          hc.plasticGray.left,
          hc.plasticGray.right,
          for (final f in hc.fabrics) ...[f.top, f.left, f.right],
          for (final l in hc.foliage) ...[l.top, l.left, l.right],
          hc.terracotta.top,
          hc.terracotta.left,
          hc.terracotta.right,
          hc.soil.top,
          hc.soil.left,
          hc.soil.right,
          ...hc.bookSpines,
          hc.glassFill,
          hc.glassHighlight,
          hc.screenBezel,
          hc.screenGlow,
          hc.screenAccent,
          hc.screenCodeLine,
          hc.tvScreenBase,
          hc.tvScreenWarm,
          hc.tvScreenCool,
          hc.coffeeBody.top,
          hc.coffeeBody.left,
          hc.coffeeBody.right,
          hc.coffeeLiquid,
          for (final r in hc.rugs) ...[r.top, r.left, r.right],
          hc.entranceMat.top,
          hc.entranceMat.left,
          hc.entranceMat.right,
          hc.paper,
          hc.paperLine,
          hc.waterTint,
          hc.outline,
          hc.outlineStrong,
        ];
        for (final c in bodyColors) {
          expect(
            c.a,
            equals(1.0),
            reason: 'Màu $c ở highContrast phải đục 100%',
          );
        }
      }
    });
  });

  group('OfficeIsoPrimitives', () {
    test('hoạt động độc lập với hàm chiếu tuỳ chỉnh không phụ thuộc OfficeProjection', () {
      Offset customProject(double gx, double gy, [double gz = 0]) =>
          Offset(100 + (gx - gy) * 20, 100 + (gx + gy - 2 * gz) * 10);

      final primitives = OfficeIsoPrimitives(project: customProject);
      final palette = _buildPalette(isDark: true);
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);

      primitives.drawContactShadow(
        canvas,
        const Rect.fromLTRB(0, 0, 1, 1),
        outerColor: palette.shadowOuter,
        innerColor: palette.shadowInner,
      );
      primitives.drawBox(
        canvas,
        rect: const Rect.fromLTRB(0, 0, 1, 1),
        bottomZ: 0,
        topZ: 0.6,
        material: palette.woodLight,
        strokeColor: palette.outline,
      );
      primitives.drawSlopedBox(
        canvas,
        rect: const Rect.fromLTRB(1, 0, 2, 1),
        bottomZ: 0,
        zTopLeft: 0.2,
        zTopRight: 0.6,
        zBottomRight: 0.6,
        zBottomLeft: 0.2,
        material: palette.metalLight,
      );
      primitives.drawCylinder(
        canvas,
        cx: 0.5,
        cy: 1.5,
        rx: 0.3,
        ry: 0.3,
        bottomZ: 0,
        topZ: 0.5,
        material: palette.terracotta,
      );
      primitives.drawIsoOrb(
        canvas,
        cx: 0.5,
        cy: 1.5,
        cz: 0.7,
        rx: 0.3,
        ry: 0.3,
        rz: 0.2,
        material: palette.foliage.first,
      );

      final pic = recorder.endRecording();
      expect(pic.approximateBytesUsed, greaterThan(0));
      pic.dispose();
    });
  });

  group('OfficeFurniturePainterKit', () {
    test('vẽ đủ 33 loại x 4 hướng x 3 biến thể không lỗi, không rỗng và nằm gọn trong footprint + chiều cao 1.6', () async {
      expect(OfficeFurnitureKind.values.length, equals(33));
      final palette = _buildPalette(isDark: true);
      // Biên dung sai nhỏ (3px) cho nét viền hairline và khử răng cưa.
      const strokeTolerance = 3.0;

      for (final kind in OfficeFurnitureKind.values) {
        for (var turns = 0; turns < 4; turns++) {
          for (var variant = 0; variant < 3; variant++) {
            final item = OfficeFurniture(
              kind,
              5.0,
              6.0,
              quarterTurns: turns,
              variant: variant,
            );
            final result = await _renderFurniture(item: item, palette: palette);
            final allowed = result.allowedInImage.inflate(strokeTolerance);
            var insidePixels = 0;
            var outsidePixels = 0;

            final bytes = result.bytes;
            for (var y = 0; y < result.height; y++) {
              for (var x = 0; x < result.width; x++) {
                final alpha = bytes[(y * result.width + x) * 4 + 3];
                if (alpha == 0) continue;
                final inside =
                    x >= allowed.left &&
                    x <= allowed.right &&
                    y >= allowed.top &&
                    y <= allowed.bottom;
                if (inside) {
                  insidePixels++;
                } else {
                  outsidePixels++;
                }
              }
            }

            expect(
              insidePixels,
              greaterThan(0),
              reason: '$kind q=$turns v=$variant phải vẽ ra hình không rỗng',
            );
            expect(
              outsidePixels,
              equals(0),
              reason:
                  '$kind q=$turns v=$variant có $outsidePixels pixel tràn ngoài vùng footprint + z<=1.6',
            );
          }
        }
      }
    });

    test(
      'vẽ cùng một món hai lần cho ra ảnh byte giống hệt nhau (xác định)',
      () async {
        final palette = _buildPalette(isDark: false);
        for (final kind in OfficeFurnitureKind.values) {
          final item = OfficeFurniture(
            kind,
            3.5,
            4.5,
            quarterTurns: kind.index % 4,
            variant: kind.index % 3,
          );
          final first = await _renderFurniture(item: item, palette: palette);
          final second = await _renderFurniture(item: item, palette: palette);
          expect(
            first.bytes,
            equals(second.bytes),
            reason: '$kind phải vẽ xác định (deterministic)',
          );
        }
      },
    );

    test(
      'chế độ highContrast vẽ được toàn bộ 33 loại không lỗi và không rỗng',
      () async {
        final palette = _buildPalette(isDark: true, highContrast: true);
        for (final kind in OfficeFurnitureKind.values) {
          final item = OfficeFurniture(kind, 4.0, 4.0, variant: 1);
          final rendered = await _renderFurniture(item: item, palette: palette);
          var opaqueCount = 0;
          for (var i = 3; i < rendered.bytes.length; i += 4) {
            if (rendered.bytes[i] > 0) opaqueCount++;
          }
          expect(
            opaqueCount,
            greaterThan(0),
            reason: '$kind ở highContrast phải hiển thị rõ nét',
          );
        }
      },
    );

    test('depthOf trả gx+gy góc xa nhất của footprint và đơn điệu tăng khi gx hoặc gy tăng', () {
      final kit = OfficeFurniturePainterKit(
        project: const OfficeProjection().toScreen,
        palette: _buildPalette(isDark: true),
      );

      for (final kind in OfficeFurnitureKind.values) {
        for (var turns = 0; turns < 4; turns++) {
          final base = OfficeFurniture(kind, 2.0, 3.0, quarterTurns: turns);
          final shiftedX = OfficeFurniture(
            kind,
            3.25,
            3.0,
            quarterTurns: turns,
          );
          final shiftedY = OfficeFurniture(kind, 2.0, 4.5, quarterTurns: turns);

          final dBase = kit.depthOf(base);
          final dX = kit.depthOf(shiftedX);
          final dY = kit.depthOf(shiftedY);

          expect(
            dBase,
            closeTo(base.footprint.right + base.footprint.bottom, 1e-9),
          );
          expect(dX, greaterThan(dBase));
          expect(dY, greaterThan(dBase));
          expect(dX - dBase, closeTo(1.25, 1e-9));
          expect(dY - dBase, closeTo(1.5, 1e-9));
        }
      }
    });

    test('hỗ trợ ghi đè width/depth và variant âm/lớn không gây lỗi hoặc tràn khung', () async {
      final palette = _buildPalette(isDark: true);
      final customItems = [
        const OfficeFurniture(
          OfficeFurnitureKind.workDesk,
          2,
          2,
          quarterTurns: 1,
          variant: -5,
          width: 2.4,
          depth: 1.2,
        ),
        const OfficeFurniture(
          OfficeFurnitureKind.bookshelf,
          4,
          5,
          quarterTurns: 3,
          variant: 99,
          width: 1.6,
          depth: 0.5,
        ),
      ];

      for (final item in customItems) {
        final rendered = await _renderFurniture(item: item, palette: palette);
        final allowed = rendered.allowedInImage.inflate(3.0);
        var outside = 0;
        var inside = 0;
        for (var y = 0; y < rendered.height; y++) {
          for (var x = 0; x < rendered.width; x++) {
            if (rendered.bytes[(y * rendered.width + x) * 4 + 3] == 0) continue;
            if (x >= allowed.left &&
                x <= allowed.right &&
                y >= allowed.top &&
                y <= allowed.bottom) {
              inside++;
            } else {
              outside++;
            }
          }
        }
        expect(inside, greaterThan(0));
        expect(outside, equals(0));
      }
    });

    test('wallTv treo tường ở cao độ 0.7..1.5, đổi nội dung theo 3 variant và xoay 4 hướng', () async {
      final palette = _buildPalette(isDark: true);
      const strokeTolerance = 3.0;

      // Kiểm tra nằm gọn trong khoảng cao độ treo tường ~0.7..1.5 cho cả 4 hướng x 3 biến thể.
      for (var turns = 0; turns < 4; turns++) {
        for (var variant = 0; variant < 3; variant++) {
          final tv = OfficeFurniture(
            OfficeFurnitureKind.wallTv,
            4.0,
            4.0,
            quarterTurns: turns,
            variant: variant,
          );
          final rendered = await _renderFurniture(
            item: tv,
            palette: palette,
            minZ: 0.65,
            maxZ: 1.52,
          );
          final allowed = rendered.allowedInImage.inflate(strokeTolerance);
          var inside = 0;
          var outside = 0;
          for (var y = 0; y < rendered.height; y++) {
            for (var x = 0; x < rendered.width; x++) {
              if (rendered.bytes[(y * rendered.width + x) * 4 + 3] == 0) {
                continue;
              }
              if (x >= allowed.left &&
                  x <= allowed.right &&
                  y >= allowed.top &&
                  y <= allowed.bottom) {
                inside++;
              } else {
                outside++;
              }
            }
          }
          expect(inside, greaterThan(0));
          expect(
            outside,
            equals(0),
            reason:
                'wallTv q=$turns v=$variant phải nằm trong dải cao độ 0.65..1.52',
          );
        }
      }

      // 3 biến thể ở hướng mặt trước (q = 0) phải hiển thị nội dung màn hình khác nhau.
      final tv0 = await _renderFurniture(
        item: const OfficeFurniture(
          OfficeFurnitureKind.wallTv,
          4.0,
          4.0,
          variant: 0,
        ),
        palette: palette,
      );
      final tv1 = await _renderFurniture(
        item: const OfficeFurniture(
          OfficeFurnitureKind.wallTv,
          4.0,
          4.0,
          variant: 1,
        ),
        palette: palette,
      );
      final tv2 = await _renderFurniture(
        item: const OfficeFurniture(
          OfficeFurnitureKind.wallTv,
          4.0,
          4.0,
          variant: 2,
        ),
        palette: palette,
      );
      expect(tv0.bytes, isNot(equals(tv1.bytes)));
      expect(tv1.bytes, isNot(equals(tv2.bytes)));
      expect(tv0.bytes, isNot(equals(tv2.bytes)));
    });

    test('coffeeMachine đứng cao <= 1.2, đổi kiểu theo 3 variant và xoay 4 hướng', () async {
      final palette = _buildPalette(isDark: true);
      const strokeTolerance = 3.0;

      for (var turns = 0; turns < 4; turns++) {
        for (var variant = 0; variant < 3; variant++) {
          final machine = OfficeFurniture(
            OfficeFurnitureKind.coffeeMachine,
            4.0,
            4.0,
            quarterTurns: turns,
            variant: variant,
          );
          final rendered = await _renderFurniture(
            item: machine,
            palette: palette,
            maxZ: 1.2,
          );
          final allowed = rendered.allowedInImage.inflate(strokeTolerance);
          var inside = 0;
          var outside = 0;
          for (var y = 0; y < rendered.height; y++) {
            for (var x = 0; x < rendered.width; x++) {
              if (rendered.bytes[(y * rendered.width + x) * 4 + 3] == 0) {
                continue;
              }
              if (x >= allowed.left &&
                  x <= allowed.right &&
                  y >= allowed.top &&
                  y <= allowed.bottom) {
                inside++;
              } else {
                outside++;
              }
            }
          }
          expect(inside, greaterThan(0));
          expect(
            outside,
            equals(0),
            reason:
                'coffeeMachine q=$turns v=$variant phải nằm trong footprint và z <= 1.2',
          );
        }
      }

      // 3 biến thể máy cà phê phải cho ảnh khác nhau rõ rệt.
      final cm0 = await _renderFurniture(
        item: const OfficeFurniture(
          OfficeFurnitureKind.coffeeMachine,
          4.0,
          4.0,
          variant: 0,
        ),
        palette: palette,
      );
      final cm1 = await _renderFurniture(
        item: const OfficeFurniture(
          OfficeFurnitureKind.coffeeMachine,
          4.0,
          4.0,
          variant: 1,
        ),
        palette: palette,
      );
      final cm2 = await _renderFurniture(
        item: const OfficeFurniture(
          OfficeFurnitureKind.coffeeMachine,
          4.0,
          4.0,
          variant: 2,
        ),
        palette: palette,
      );
      expect(cm0.bytes, isNot(equals(cm1.bytes)));
      expect(cm1.bytes, isNot(equals(cm2.bytes)));
      expect(cm0.bytes, isNot(equals(cm2.bytes)));
    });
  });
}
