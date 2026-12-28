import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/office_map/presentation/furniture/office_iso_primitives.dart';

export 'office_iso_primitives.dart' show IsoMaterial;

/// Bảng màu vật liệu cho thư viện nội thất văn phòng isometric.
///
/// Toàn bộ màu đều lấy từ [ColorScheme] và [AppStatusColors] của theme hiện hành
/// hoặc dẫn xuất có kiểm soát qua [HSLColor] / [Color.alphaBlend] / [Color.lerp].
/// Khi [highContrast] bật, tất cả vật liệu chuyển sang bề mặt đục hoàn toàn
/// (alpha = 1.0) và viền được tăng độ tương phản.
@immutable
class OfficePalette {
  factory OfficePalette({
    required ColorScheme scheme,
    required AppStatusColors status,
    required bool isDark,
    bool highContrast = false,
  }) {
    final bg = scheme.surface;

    // Gỗ: dẫn xuất từ sắc ấm của status.warning, hòa vào nền bề mặt để dịu mắt.
    final warmHue = HSLColor.fromColor(status.warning).hue;
    final woodLightBase = _avoidBackground(
      _hslDerived(
        hue: (warmHue + 4) % 360,
        saturation: highContrast ? 0.42 : (isDark ? 0.34 : 0.40),
        lightness: isDark ? 0.56 : 0.68,
      ),
      bg,
      isDark: isDark,
    );
    final woodWarmBase = _avoidBackground(
      _hslDerived(
        hue: (warmHue - 4 + 360) % 360,
        saturation: highContrast ? 0.46 : (isDark ? 0.38 : 0.44),
        lightness: isDark ? 0.44 : 0.54,
      ),
      bg,
      isDark: isDark,
    );
    final woodDarkBase = _avoidBackground(
      _hslDerived(
        hue: (warmHue - 10 + 360) % 360,
        saturation: highContrast ? 0.42 : (isDark ? 0.34 : 0.38),
        lightness: isDark ? 0.30 : 0.36,
      ),
      bg,
      isDark: isDark,
    );

    // Kim loại sáng (nhôm/inox) và kim loại tối (thép đen/khung máy).
    final neutralHue = HSLColor.fromColor(scheme.outline).hue;
    final metalLightBase = _avoidBackground(
      _hslDerived(
        hue: neutralHue,
        saturation: isDark ? 0.08 : 0.10,
        lightness: isDark ? 0.58 : 0.72,
      ),
      bg,
      isDark: isDark,
    );
    final metalDarkBase = _avoidBackground(
      _hslDerived(
        hue: neutralHue,
        saturation: isDark ? 0.12 : 0.14,
        lightness: isDark ? 0.28 : 0.34,
      ),
      bg,
      isDark: isDark,
    );

    // Nhựa trắng ngà và nhựa xám kỹ thuật.
    final plasticLightBase = _avoidBackground(
      _hslDerived(
        hue: neutralHue,
        saturation: isDark ? 0.06 : 0.08,
        lightness: isDark ? 0.74 : 0.86,
      ),
      bg,
      isDark: isDark,
    );
    final plasticGrayBase = _avoidBackground(
      _hslDerived(
        hue: neutralHue,
        saturation: isDark ? 0.08 : 0.10,
        lightness: isDark ? 0.44 : 0.62,
      ),
      bg,
      isDark: isDark,
    );

    // Vải bọc sofa / ghế (4 biến thể từ các token màu theme).
    final fabrics = List<IsoMaterial>.unmodifiable([
      _shade(
        _avoidBackground(
          _toneFrom(
            scheme.primary,
            saturation: highContrast ? 0.56 : (isDark ? 0.42 : 0.48),
            lightness: isDark ? 0.42 : 0.50,
          ),
          bg,
          isDark: isDark,
        ),
        highContrast: highContrast,
      ),
      _shade(
        _avoidBackground(
          _toneFrom(
            status.warning,
            hueShift: -14,
            saturation: highContrast ? 0.54 : (isDark ? 0.42 : 0.46),
            lightness: isDark ? 0.44 : 0.52,
          ),
          bg,
          isDark: isDark,
        ),
        highContrast: highContrast,
      ),
      _shade(
        _avoidBackground(
          _toneFrom(
            status.success,
            hueShift: -8,
            saturation: highContrast ? 0.50 : (isDark ? 0.38 : 0.42),
            lightness: isDark ? 0.40 : 0.48,
          ),
          bg,
          isDark: isDark,
        ),
        highContrast: highContrast,
      ),
      _shade(
        _avoidBackground(
          _toneFrom(
            scheme.tertiary,
            saturation: highContrast ? 0.52 : (isDark ? 0.38 : 0.44),
            lightness: isDark ? 0.44 : 0.52,
          ),
          bg,
          isDark: isDark,
        ),
        highContrast: highContrast,
      ),
    ]);

    // Lá cây (3 sắc xanh dẫn xuất từ status.success) + chậu đất nung + đất.
    final foliage = List<IsoMaterial>.unmodifiable([
      _shade(
        _avoidBackground(
          _toneFrom(
            status.success,
            hueShift: -14,
            saturation: highContrast ? 0.58 : (isDark ? 0.46 : 0.50),
            lightness: isDark ? 0.42 : 0.46,
          ),
          bg,
          isDark: isDark,
        ),
        highContrast: highContrast,
      ),
      _shade(
        _avoidBackground(
          _toneFrom(
            status.success,
            hueShift: -28,
            saturation: highContrast ? 0.56 : (isDark ? 0.44 : 0.48),
            lightness: isDark ? 0.34 : 0.38,
          ),
          bg,
          isDark: isDark,
        ),
        highContrast: highContrast,
      ),
      _shade(
        _avoidBackground(
          _toneFrom(
            status.success,
            hueShift: -42,
            saturation: highContrast ? 0.54 : (isDark ? 0.44 : 0.48),
            lightness: isDark ? 0.48 : 0.54,
          ),
          bg,
          isDark: isDark,
        ),
        highContrast: highContrast,
      ),
    ]);

    final terracotta = _shade(
      _avoidBackground(
        _toneFrom(
          status.warning,
          hueShift: -18,
          saturation: highContrast ? 0.54 : 0.46,
          lightness: isDark ? 0.46 : 0.52,
        ),
        bg,
        isDark: isDark,
      ),
      highContrast: highContrast,
    );

    final soil = _shade(
      _avoidBackground(
        _toneFrom(
          status.warning,
          hueShift: -12,
          saturation: 0.24,
          lightness: isDark ? 0.22 : 0.26,
        ),
        bg,
        isDark: isDark,
      ),
      highContrast: highContrast,
    );

    // 8 màu gáy sách / lon nước / ghi chú đa sắc dẫn xuất từ hệ màu theme.
    final bookLightness = isDark ? 0.56 : 0.50;
    final bookSat = highContrast ? 0.68 : 0.58;
    final bookSpines = List<Color>.unmodifiable([
      _toneFrom(scheme.primary, saturation: bookSat, lightness: bookLightness),
      _toneFrom(status.warning, saturation: bookSat, lightness: bookLightness),
      _toneFrom(status.success, saturation: bookSat, lightness: bookLightness),
      _toneFrom(scheme.error, saturation: bookSat, lightness: bookLightness),
      _toneFrom(scheme.tertiary, saturation: bookSat, lightness: bookLightness),
      _toneFrom(
        scheme.primary,
        hueShift: 45,
        saturation: bookSat,
        lightness: bookLightness + 0.04,
      ),
      _toneFrom(
        status.warning,
        hueShift: 18,
        saturation: bookSat,
        lightness: bookLightness + 0.06,
      ),
      _toneFrom(
        scheme.secondary,
        hueShift: -24,
        saturation: bookSat * 0.85,
        lightness: bookLightness,
      ),
    ]);

    // Kính: mờ trong ở chế độ thường, đục rõ nét khi bật highContrast.
    final glassBase = _avoidBackground(
      _toneFrom(
        scheme.primary,
        hueShift: -16,
        saturation: highContrast ? 0.42 : 0.38,
        lightness: isDark ? 0.62 : 0.78,
      ),
      bg,
      isDark: isDark,
    );
    final glassFill = highContrast
        ? glassBase
        : glassBase.withValues(alpha: isDark ? 0.42 : 0.46);
    final glassHighlight = highContrast
        ? _toneFrom(
            glassBase,
            saturation: 0.20,
            lightness: isDark ? 0.82 : 0.90,
          )
        : _toneFrom(
            glassBase,
            saturation: 0.16,
            lightness: isDark ? 0.86 : 0.92,
          ).withValues(alpha: 0.58);

    // Màn hình đang sáng.
    final screenBezel = _avoidBackground(
      _hslDerived(
        hue: neutralHue,
        saturation: 0.10,
        lightness: isDark ? 0.20 : 0.24,
      ),
      bg,
      isDark: isDark,
    );
    final screenGlow = _avoidBackground(
      _toneFrom(
        scheme.primary,
        saturation: highContrast ? 0.72 : (isDark ? 0.60 : 0.58),
        lightness: isDark ? 0.58 : 0.62,
      ),
      bg,
      isDark: isDark,
    );
    final screenAccent = _toneFrom(
      status.success,
      saturation: highContrast ? 0.74 : 0.62,
      lightness: isDark ? 0.68 : 0.72,
    );
    final screenCodeLine = _toneFrom(
      scheme.primary,
      saturation: 0.25,
      lightness: isDark ? 0.84 : 0.88,
    );

    // Màn hình TV phòng giải trí (nền phim sâu + sọc sáng ấm/lạnh).
    final tvScreenBase = _avoidBackground(
      _toneFrom(
        scheme.primary,
        hueShift: -10,
        saturation: highContrast ? 0.46 : (isDark ? 0.36 : 0.40),
        lightness: isDark ? 0.24 : 0.28,
      ),
      bg,
      isDark: isDark,
    );
    final tvScreenWarm = _avoidBackground(
      _toneFrom(
        status.warning,
        hueShift: -8,
        saturation: highContrast ? 0.72 : (isDark ? 0.60 : 0.64),
        lightness: isDark ? 0.62 : 0.66,
      ),
      bg,
      isDark: isDark,
    );
    final tvScreenCool = _avoidBackground(
      _toneFrom(
        scheme.tertiary,
        hueShift: 8,
        saturation: highContrast ? 0.68 : (isDark ? 0.54 : 0.58),
        lightness: isDark ? 0.56 : 0.60,
      ),
      bg,
      isDark: isDark,
    );

    // Máy pha cà phê: thân máy tông espresso và màu cà phê rang đậm.
    final coffeeBodyBase = _avoidBackground(
      _toneFrom(
        scheme.error,
        hueShift: 8,
        saturation: highContrast ? 0.54 : (isDark ? 0.40 : 0.46),
        lightness: isDark ? 0.36 : 0.44,
      ),
      bg,
      isDark: isDark,
    );
    final coffeeLiquid = _avoidBackground(
      _toneFrom(
        status.warning,
        hueShift: -16,
        saturation: highContrast ? 0.50 : 0.42,
        lightness: isDark ? 0.22 : 0.25,
      ),
      bg,
      isDark: isDark,
    );

    // Thảm (3 biến thể màu dịu) và thảm chùi chân lối vào.
    final rugs = List<IsoMaterial>.unmodifiable([
      _shade(
        _avoidBackground(
          _toneFrom(
            scheme.primary,
            saturation: highContrast ? 0.36 : 0.24,
            lightness: isDark ? 0.30 : 0.74,
          ),
          bg,
          isDark: isDark,
        ),
        highContrast: highContrast,
      ),
      _shade(
        _avoidBackground(
          _toneFrom(
            status.warning,
            hueShift: -8,
            saturation: highContrast ? 0.38 : 0.26,
            lightness: isDark ? 0.32 : 0.76,
          ),
          bg,
          isDark: isDark,
        ),
        highContrast: highContrast,
      ),
      _shade(
        _avoidBackground(
          _toneFrom(
            status.success,
            hueShift: -12,
            saturation: highContrast ? 0.36 : 0.24,
            lightness: isDark ? 0.30 : 0.75,
          ),
          bg,
          isDark: isDark,
        ),
        highContrast: highContrast,
      ),
    ]);

    final entranceMat = _shade(
      _avoidBackground(
        _hslDerived(
          hue: neutralHue,
          saturation: 0.10,
          lightness: isDark ? 0.26 : 0.42,
        ),
        bg,
        isDark: isDark,
      ),
      highContrast: highContrast,
    );

    // Giấy trắng / bảng trắng (tách biệt với màu nền trong cả sáng và tối).
    final paper = _avoidBackground(
      _hslDerived(
        hue: warmHue,
        saturation: 0.08,
        lightness: isDark ? 0.84 : 0.92,
      ),
      bg,
      isDark: isDark,
    );
    final paperLine = _hslDerived(
      hue: neutralHue,
      saturation: 0.10,
      lightness: isDark ? 0.56 : 0.62,
    );

    // Nước trong bình lọc và chậu rửa.
    final waterBase = _avoidBackground(
      _toneFrom(
        scheme.primary,
        hueShift: -20,
        saturation: highContrast ? 0.56 : 0.50,
        lightness: isDark ? 0.60 : 0.70,
      ),
      bg,
      isDark: isDark,
    );
    final waterTint = highContrast
        ? waterBase
        : waterBase.withValues(alpha: 0.78);

    // Đường viền hairline và viền nhấn.
    final outline = highContrast
        ? scheme.onSurface
        : Color.alphaBlend(
            scheme.outline.withValues(alpha: isDark ? 0.68 : 0.58),
            scheme.surfaceContainerLowest,
          );
    final outlineStrong = highContrast
        ? scheme.onSurface
        : Color.alphaBlend(
            scheme.onSurface.withValues(alpha: isDark ? 0.42 : 0.36),
            scheme.outline,
          );

    // Bóng tiếp xúc: dùng đa giác alpha thấp khi chế độ thường; ẩn khi highContrast
    // để bảo đảm không có lớp trong suốt che phủ.
    final shadowOuter = highContrast
        ? scheme.shadow.withValues(alpha: 0)
        : scheme.shadow.withValues(alpha: isDark ? 0.22 : 0.11);
    final shadowInner = highContrast
        ? scheme.shadow.withValues(alpha: 0)
        : scheme.shadow.withValues(alpha: isDark ? 0.34 : 0.18);

    return OfficePalette._(
      isDark: isDark,
      highContrast: highContrast,
      background: bg,
      woodLight: _shade(woodLightBase, highContrast: highContrast),
      woodWarm: _shade(woodWarmBase, highContrast: highContrast),
      woodDark: _shade(woodDarkBase, highContrast: highContrast),
      metalLight: _shade(metalLightBase, highContrast: highContrast),
      metalDark: _shade(metalDarkBase, highContrast: highContrast),
      plasticLight: _shade(plasticLightBase, highContrast: highContrast),
      plasticGray: _shade(plasticGrayBase, highContrast: highContrast),
      fabrics: fabrics,
      foliage: foliage,
      terracotta: terracotta,
      soil: soil,
      bookSpines: bookSpines,
      glassFill: glassFill,
      glassHighlight: glassHighlight,
      screenBezel: screenBezel,
      screenGlow: screenGlow,
      screenAccent: screenAccent,
      screenCodeLine: screenCodeLine,
      tvScreenBase: tvScreenBase,
      tvScreenWarm: tvScreenWarm,
      tvScreenCool: tvScreenCool,
      coffeeBody: _shade(coffeeBodyBase, highContrast: highContrast),
      coffeeLiquid: coffeeLiquid,
      rugs: rugs,
      entranceMat: entranceMat,
      paper: paper,
      paperLine: paperLine,
      waterTint: waterTint,
      ledActive: status.success,
      ledWarning: status.warning,
      ledInfo: scheme.primary,
      ledError: scheme.error,
      outline: outline,
      outlineStrong: outlineStrong,
      outlineWidth: highContrast ? 1.35 : 0.75,
      shadowOuter: shadowOuter,
      shadowInner: shadowInner,
    );
  }

  const OfficePalette._({
    required this.isDark,
    required this.highContrast,
    required this.background,
    required this.woodLight,
    required this.woodWarm,
    required this.woodDark,
    required this.metalLight,
    required this.metalDark,
    required this.plasticLight,
    required this.plasticGray,
    required this.fabrics,
    required this.foliage,
    required this.terracotta,
    required this.soil,
    required this.bookSpines,
    required this.glassFill,
    required this.glassHighlight,
    required this.screenBezel,
    required this.screenGlow,
    required this.screenAccent,
    required this.screenCodeLine,
    required this.tvScreenBase,
    required this.tvScreenWarm,
    required this.tvScreenCool,
    required this.coffeeBody,
    required this.coffeeLiquid,
    required this.rugs,
    required this.entranceMat,
    required this.paper,
    required this.paperLine,
    required this.waterTint,
    required this.ledActive,
    required this.ledWarning,
    required this.ledInfo,
    required this.ledError,
    required this.outline,
    required this.outlineStrong,
    required this.outlineWidth,
    required this.shadowOuter,
    required this.shadowInner,
  });

  final bool isDark;
  final bool highContrast;
  final Color background;

  final IsoMaterial woodLight;
  final IsoMaterial woodWarm;
  final IsoMaterial woodDark;
  final IsoMaterial metalLight;
  final IsoMaterial metalDark;
  final IsoMaterial plasticLight;
  final IsoMaterial plasticGray;

  /// Các biến thể vải bọc sofa, ghế bành và ghế văn phòng.
  final List<IsoMaterial> fabrics;

  /// Các sắc độ lá cây (tươi, đậm, sáng).
  final List<IsoMaterial> foliage;
  final IsoMaterial terracotta;
  final IsoMaterial soil;

  /// 8 màu đa sắc cho gáy sách, lon nước và ghi chú.
  final List<Color> bookSpines;

  final Color glassFill;
  final Color glassHighlight;

  final Color screenBezel;
  final Color screenGlow;
  final Color screenAccent;
  final Color screenCodeLine;

  /// Bảng màu màn hình TV phòng giải trí (nền phim + dải sáng ấm/lạnh).
  final Color tvScreenBase;
  final Color tvScreenWarm;
  final Color tvScreenCool;

  /// Vật liệu thân máy pha cà phê (biến thể espresso) và màu nước cà phê.
  final IsoMaterial coffeeBody;
  final Color coffeeLiquid;

  /// Các biến thể màu thảm trải sàn.
  final List<IsoMaterial> rugs;
  final IsoMaterial entranceMat;

  final Color paper;
  final Color paperLine;
  final Color waterTint;

  final Color ledActive;
  final Color ledWarning;
  final Color ledInfo;
  final Color ledError;

  final Color outline;
  final Color outlineStrong;
  final double outlineWidth;
  final Color shadowOuter;
  final Color shadowInner;

  /// Lấy vật liệu vải theo [variant] (xác định, hỗ trợ mọi số nguyên).
  IsoMaterial fabricFor(int variant) =>
      fabrics[_posMod(variant, fabrics.length)];

  /// Lấy sắc lá theo [variant].
  IsoMaterial foliageFor(int variant) =>
      foliage[_posMod(variant, foliage.length)];

  /// Lấy màu thảm theo [variant].
  IsoMaterial rugFor(int variant) => rugs[_posMod(variant, rugs.length)];

  /// Lấy màu gáy sách theo chỉ số [index].
  Color bookSpineAt(int index) => bookSpines[_posMod(index, bookSpines.length)];

  /// Lấy màu gỗ theo [variant]: 0 nhạt, 1 ấm, 2 đậm.
  IsoMaterial woodFor(int variant) => switch (_posMod(variant, 3)) {
    1 => woodWarm,
    2 => woodDark,
    _ => woodLight,
  };

  static int _posMod(int value, int length) =>
      ((value % length) + length) % length;

  static Color _hslDerived({
    required double hue,
    required double saturation,
    required double lightness,
  }) => HSLColor.fromAHSL(
    1.0,
    ((hue % 360) + 360) % 360,
    saturation.clamp(0.0, 1.0),
    lightness.clamp(0.08, 0.94),
  ).toColor();

  static Color _toneFrom(
    Color source, {
    double hueShift = 0,
    required double saturation,
    required double lightness,
  }) {
    final hsl = HSLColor.fromColor(source);
    return _hslDerived(
      hue: hsl.hue + hueShift,
      saturation: saturation,
      lightness: lightness,
    );
  }

  /// Bảo đảm màu vật liệu luôn tách biệt rõ khỏi màu nền [background].
  static Color _avoidBackground(
    Color candidate,
    Color background, {
    required bool isDark,
  }) {
    final cHsl = HSLColor.fromColor(candidate);
    final bHsl = HSLColor.fromColor(background);
    if ((cHsl.lightness - bHsl.lightness).abs() < 0.08) {
      final nudged = isDark
          ? (bHsl.lightness + 0.14).clamp(0.18, 0.90)
          : (bHsl.lightness - 0.14).clamp(0.14, 0.88);
      return cHsl.withLightness(nudged).withAlpha(1.0).toColor();
    }
    return candidate.withValues(alpha: 1.0);
  }

  /// Sinh 3 mặt đổ sáng (trên sáng nhất, trái trung bình, phải tối nhất) luôn đục 100%.
  static IsoMaterial _shade(Color base, {required bool highContrast}) {
    final hsl = HSLColor.fromColor(base).withAlpha(1.0);
    final topBoost = highContrast ? 0.11 : 0.08;
    final leftDrop = highContrast ? 0.02 : 0.015;
    final rightDrop = highContrast ? 0.16 : 0.12;
    return IsoMaterial(
      top: hsl
          .withLightness((hsl.lightness + topBoost).clamp(0.16, 0.95))
          .toColor(),
      left: hsl
          .withLightness((hsl.lightness - leftDrop).clamp(0.12, 0.90))
          .toColor(),
      right: hsl
          .withLightness((hsl.lightness - rightDrop).clamp(0.08, 0.82))
          .toColor(),
    );
  }
}
