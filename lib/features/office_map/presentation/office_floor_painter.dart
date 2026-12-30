import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show ValueListenable, mapEquals, visibleForTesting;
import 'package:flutter/scheduler.dart' show SchedulerBinding;
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/presentation/furniture/office_furniture_kind.dart';
import 'package:muop_agent/features/office_map/presentation/furniture/office_furniture_painter.dart';
import 'package:muop_agent/features/office_map/presentation/furniture/office_iso_primitives.dart';
import 'package:muop_agent/features/office_map/presentation/furniture/office_palette.dart';
import 'package:muop_agent/features/office_map/presentation/office_floor_plan.dart';
import 'package:muop_agent/features/office_map/presentation/office_layout.dart';
import 'package:muop_agent/features/office_map/presentation/office_world_bake.dart';

/// Vẽ nền văn phòng 2.5D chi tiết cắt lớp isometric theo [OfficeLayout].
///
/// Dựng toàn bộ mặt bằng chữ L (12+ phòng và 2 hành lang) từ dữ liệu mặt bằng:
/// bệ chân đế có bóng nền, sàn từng phòng theo [OfficeFloorMaterial] kèm viền
/// chân tường và sắc độ riêng, decal sàn (thảm, thảm cửa), nhãn chìm cho mọi
/// phòng, bóng tường mềm không làm mờ, tường đặc dày có mặt trên, khung cửa,
/// tường kính phản chiếu, cửa sổ ngoài và toàn bộ nội thất vẽ bằng
/// [OfficeFurniturePainterKit] sắp xếp độ sâu chính xác cùng tường.
class OfficeFloorPainter extends CustomPainter {
  OfficeFloorPainter({
    required this.layout,
    required this.origin,
    required this.scheme,
    required this.status,
    required this.isDark,
    this.highContrast = false,
    this.highlightedZone,
    this.highlightedRoomId,
    this.zoneLabels = const {},
    this.labelFontFamily,
    this.bake,
    this.bakeLevel,
    @visibleForTesting this.syncBuildForTest = false,
  }) : super(repaint: _mergeRepaint(bake, bakeLevel, _coldBuildProgress));

  final OfficeLayout layout;
  final Offset origin;
  final ColorScheme scheme;
  final AppStatusColors status;
  final bool isDark;
  final bool highContrast;
  final OfficeZone? highlightedZone;

  /// ID phòng đang được nhấn nổi bật (hỗ trợ cả phòng trang trí không có zone).
  final String? highlightedRoomId;

  /// Tên các phòng có zone logic, vẽ mờ chìm trên sàn (có thể kèm số đếm động).
  final Map<OfficeZone, String> zoneLabels;

  /// Họ phông chữ thừa kế từ theme cho nhãn phòng vẽ trên sàn.
  final String? labelFontFamily;

  /// Bộ ảnh bitmap nền tĩnh đã nướng theo mức phóng (tùy chọn).
  final OfficeWorldBake? bake;

  /// Mức phóng mong muốn khi vẽ từ [bake] (tùy chọn).
  final ValueListenable<OfficeBakeLevel>? bakeLevel;

  /// Cờ chỉ dùng cho kiểm thử để so sánh pixel với cách dựng đồng bộ cũ.
  @visibleForTesting
  final bool syncBuildForTest;

  static Listenable _mergeRepaint(
    OfficeWorldBake? bake,
    ValueListenable<OfficeBakeLevel>? bakeLevel,
    Listenable coldBuildProgress,
  ) {
    if (bake == null && bakeLevel == null) return coldBuildProgress;
    return Listenable.merge(<Listenable>[?bake, ?bakeLevel, coldBuildProgress]);
  }

  // Hằng số hình học kiến trúc theo đơn vị ô lưới.
  static const double _outerWallThick = 0.17;
  static const double _outerGlassThick = 0.11;
  static const double _innerWallThick = 0.13;
  static const double _innerGlassThick = 0.08;
  static const double _backWallHeight = 1.58;
  static const double _innerWallHeight = 1.46;
  static const double _innerGlassHeight = 1.48;
  static const double _frontCutawayHeight = 0.86;
  static const double _slabDepth = 0.42;
  static const double _eps = 1e-4;

  static _FloorGeometryCache? _geometryCache;
  static final LinkedHashMap<_PictureCacheKey, _CachedPictures> _pictureCache =
      LinkedHashMap<_PictureCacheKey, _CachedPictures>();
  static const int _maxCachedPictures = 4;

  // Trạng thái dựng cache nền lần đầu theo từng bước nhỏ mỗi khung hình.
  static const int _sceneBatchCount = 5;
  static final ValueNotifier<int> _coldBuildProgress = ValueNotifier<int>(0);
  static _ColdBuildState? _activeBuild;
  static int _activeGeneration = 0;
  static int? _scheduledCallbackId;

  /// Tín hiệu tăng mỗi khi một bước dựng cache nền hoàn tất để painter vẽ nâng dần.
  static ValueListenable<int> get coldBuildProgress => _coldBuildProgress;

  /// Cache đầy đủ cho khóa hiện tại đã sẵn sàng để vẽ ngay hay chưa.
  bool get isCacheReady => _pictureCache.containsKey(_cacheKey());

  /// Đang có một tiến trình dựng cache nền từng bước chạy hay không.
  @visibleForTesting
  static bool get isColdBuildInProgress => _activeBuild != null;

  /// Số bước đã hoàn thành của tiến trình dựng cache hiện tại.
  @visibleForTesting
  static int get activeBuildCompletedStepsForTest =>
      _activeBuild?.completedSteps ?? 0;

  /// Xóa toàn bộ cache hình học/Picture và hủy tiến trình dựng dở (dùng cho test).
  @visibleForTesting
  static void clearCacheForTest() {
    _cancelActiveBuild();
    for (final entry in _pictureCache.values) {
      entry.dispose();
    }
    _pictureCache.clear();
    _geometryCache = null;
  }

  /// Trả về nhãn hiển thị trên sàn cho một phòng bất kỳ (phòng có zone logic
  /// ưu tiên dùng [zoneLabels], phòng trang trí dùng [OfficeRoomDef.label]).
  String labelForRoom(OfficeRoomDef room) {
    final zone = room.zone;
    if (zone != null) {
      final dynamicLabel = zoneLabels[zone];
      if (dynamicLabel != null && dynamicLabel.isNotEmpty) {
        return dynamicLabel;
      }
    }
    return room.label;
  }

  /// Phòng đang được chọn nổi bật, ưu tiên [highlightedRoomId] rồi [highlightedZone].
  bool _isRoomHighlighted(OfficeRoomDef room) {
    if (highlightedRoomId != null && highlightedRoomId == room.id) return true;
    if (highlightedZone != null && room.zone == highlightedZone) return true;
    return false;
  }

  Offset _project(double gx, double gy, [double gz = 0]) =>
      origin + layout.projection.toScreen(gx, gy, gz);

  _PictureCacheKey _cacheKey() => _PictureCacheKey(
    tileWidth: layout.projection.tileWidth,
    origin: origin,
    scheme: scheme,
    status: status,
    isDark: isDark,
    highContrast: highContrast,
  );

  /// Trả về hai lớp [ui.Picture] đã sẵn sàng trong bộ nhớ đệm để nướng bitmap,
  /// hoặc `null` nếu quá trình dựng cache nền chưa hoàn tất (không chặn UI).
  ({ui.Picture floor, ui.Picture scene, Size worldSize})? bakeSourcesIfReady(
    Size size,
  ) {
    final existing = _getCachedPictures(_cacheKey());
    if (existing == null) return null;
    return (
      floor: existing.floorBase,
      scene: existing.scene3d,
      worldSize: size,
    );
  }

  /// Xuất nguồn [ui.Picture] của hai lớp tĩnh (`floor`, `scene`) từ bộ nhớ đệm
  /// hiện có cùng kích thước thế giới [size] để [OfficeWorldBake] nướng bitmap.
  ///
  /// Giữ tương thích với các caller hiện hữu (nếu cache chưa sẵn sẽ hoàn tất
  /// đồng bộ); caller muốn không chặn UI nên dùng [bakeSourcesIfReady] kết hợp
  /// lắng nghe [coldBuildProgress].
  ({ui.Picture floor, ui.Picture scene, Size worldSize}) bakeSources(
    Size size,
  ) {
    final key = _cacheKey();
    final existing = _getCachedPictures(key);
    if (existing != null) {
      return (
        floor: existing.floorBase,
        scene: existing.scene3d,
        worldSize: size,
      );
    }
    final geometry = _resolveGeometry(layout);
    final pictures = _resolvePictures(geometry, key: key);
    return (
      floor: pictures.floorBase,
      scene: pictures.scene3d,
      worldSize: size,
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    final key = _cacheKey();
    final desiredLevel = bakeLevel?.value ?? OfficeBakeLevel.mid;
    // Chỉ dùng bản nướng đủ nét; chưa có thì vẽ vector thay vì phóng bản thấp.
    final activeBakeLevel = bake?.sharpestReadyFor(desiredLevel);

    // Chế độ đồng bộ phục vụ kiểm thử đối chiếu pixel với cách dựng cũ.
    if (syncBuildForTest) {
      final geometry = _resolveGeometry(layout);
      _CachedPictures? pictures;
      _CachedPictures resolveSync() =>
          pictures ??= _resolvePictures(geometry, key: key);

      final paintedFloor =
          activeBakeLevel != null && bake!.paintFloor(canvas, activeBakeLevel);
      if (!paintedFloor) {
        canvas.drawPicture(resolveSync().floorBase);
      }
      _paintRoomHighlights(canvas);
      _paintRoomLabels(canvas, geometry);
      final paintedScene =
          activeBakeLevel != null && bake!.paintScene(canvas, activeBakeLevel);
      if (!paintedScene) {
        canvas.drawPicture(resolveSync().scene3d);
      }
      return;
    }

    // Cache đã sẵn sàng đúng khóa: vẽ ngay như cũ, không trễ khung.
    final cached = _getCachedPictures(key);
    if (cached != null) {
      final geometry = _resolveGeometry(layout);
      final paintedFloor =
          activeBakeLevel != null && bake!.paintFloor(canvas, activeBakeLevel);
      if (!paintedFloor) {
        canvas.drawPicture(cached.floorBase);
      }
      _paintRoomHighlights(canvas);
      _paintRoomLabels(canvas, geometry);
      final paintedScene =
          activeBakeLevel != null && bake!.paintScene(canvas, activeBakeLevel);
      if (!paintedScene) {
        canvas.drawPicture(cached.scene3d);
      }
      return;
    }

    // Cache chưa xong: ưu tiên bitmap bake nếu có; thiếu lớp nào mới dựng từng bước.
    final paintedFloor =
        activeBakeLevel != null && bake!.paintFloor(canvas, activeBakeLevel);
    _ColdBuildState? build;
    if (!paintedFloor) {
      build = _ensureActiveBuild(key);
    }
    final geometry =
        (activeBakeLevel != null ? _resolveGeometry(layout) : null) ??
        build?.geometry ??
        _cachedGeometryIfMatches(layout);

    // 1. Nền sàn: bitmap đã nướng -> floorBase đã ghi xong -> nền tạm phẳng rẻ.
    if (!paintedFloor) {
      final readyFloor = build?.floorBase;
      if (readyFloor != null) {
        canvas.drawPicture(readyFloor);
      } else {
        _paintPlaceholderFloor(canvas);
      }
    }

    // 2. Viền sáng phòng đang chọn & nhãn chìm trên sàn (chờ hình học để không nhảy chỗ).
    _paintRoomHighlights(canvas);
    if (geometry != null) {
      _paintRoomLabels(canvas, geometry);
    }

    // 3. Cảnh 3D: bitmap đã nướng -> bóng + các lô đã xong đúng thứ tự độ sâu.
    final paintedScene =
        activeBakeLevel != null && bake!.paintScene(canvas, activeBakeLevel);
    if (!paintedScene) {
      build ??= _ensureActiveBuild(key);
      final shadows = build.shadows;
      if (shadows != null) {
        canvas.drawPicture(shadows);
      }
      for (final batch in build.completedBatches) {
        canvas.drawPicture(batch);
      }
    }
  }

  /// Vẽ nền tạm rẻ khi cache chưa dựng xong: mỗi phòng/hành lang là một ô sàn
  /// phẳng đúng màu gốc và đúng vị trí, không họa tiết, không bóng, không nội thất.
  void _paintPlaceholderFloor(Canvas canvas) {
    final palette = OfficePalette(
      scheme: scheme,
      status: status,
      isDark: isDark,
      highContrast: highContrast,
    );
    final theme = _ArchitecturalColors(
      scheme: scheme,
      status: status,
      palette: palette,
      isDark: isDark,
      highContrast: highContrast,
    );
    final iso = OfficeIsoPrimitives(project: _project);
    final fillPaint = Paint()..style = PaintingStyle.fill;
    final borderPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = highContrast ? 1.35 : 0.85
      ..color = highContrast
          ? palette.outline
          : scheme.outlineVariant.withValues(alpha: isDark ? 0.50 : 0.65);

    for (final area in [...layout.halls, ...layout.rooms]) {
      final path = iso.floorRectPath(area.rect);
      fillPaint.color = theme.floorBaseFor(area);
      canvas.drawPath(path, fillPaint);
      canvas.drawPath(path, borderPaint);
    }
  }

  // ---------------------------------------------------------------------------
  // Lớp động: highlight phòng & nhãn chìm trên sàn cho mọi phòng
  // ---------------------------------------------------------------------------

  void _paintRoomHighlights(Canvas canvas) {
    if (highlightedZone == null && highlightedRoomId == null) return;
    final iso = OfficeIsoPrimitives(project: _project);
    final fillPaint = Paint()
      ..style = PaintingStyle.fill
      ..color = highContrast
          ? Color.alphaBlend(
              scheme.primary.withValues(alpha: 0.24),
              scheme.surfaceContainerHigh,
            )
          : scheme.primary.withValues(alpha: isDark ? 0.14 : 0.11);
    final borderPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = highContrast ? 2.6 : 2.0
      ..strokeJoin = StrokeJoin.round
      ..color = highContrast
          ? scheme.primary
          : scheme.primary.withValues(alpha: isDark ? 0.90 : 0.85);

    for (final room in layout.rooms) {
      if (!_isRoomHighlighted(room)) continue;
      final inset = room.rect.deflate(0.08);
      final path = iso.floorRectPath(inset);
      canvas.drawPath(path, fillPaint);
      canvas.drawPath(path, borderPaint);
    }
  }

  /// Vẽ tên từng phòng nằm phẳng trên sàn theo trục isometric.
  /// Phòng lớn hơn có cỡ chữ lớn hơn; phòng có zone logic dùng [zoneLabels].
  void _paintRoomLabels(Canvas canvas, _FloorGeometryCache geometry) {
    final base = layout.projection.toScreen(0, 0);
    final ex = layout.projection.toScreen(1, 0) - base;
    final ey = layout.projection.toScreen(0, 1) - base;
    final lx = ex.distance;
    final ly = ey.distance;
    if (lx == 0 || ly == 0) return;

    final color = scheme.onSurface.withValues(
      alpha: highContrast ? 0.78 : (isDark ? 0.36 : 0.40),
    );
    final matrix = Float64List.fromList([
      ex.dx / lx, ex.dy / lx, 0, 0, //
      ey.dx / ly, ey.dy / ly, 0, 0, //
      0, 0, 1, 0, //
      0, 0, 0, 1,
    ]);

    for (final room in layout.rooms) {
      final text = labelForRoom(room);
      if (text.isEmpty) continue;
      final rect = room.rect;
      final area = rect.width * rect.height;
      final byArea = 10.5 + math.sqrt(area) * 1.65;
      final fontSize = math.min(byArea, rect.width * 3.9).clamp(13.5, 29.0);
      final maxWidth = math.max(48.0, rect.width * lx * 0.90);
      final painter = TextPainter(
        text: TextSpan(
          text: text,
          style: TextStyle(
            fontFamily: labelFontFamily,
            color: color,
            fontSize: fontSize,
            fontWeight: FontWeight.w800,
            letterSpacing: rect.width >= 7 ? 1.15 : 0.5,
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        ellipsis: '…',
      )..layout(maxWidth: maxWidth);

      final anchor =
          geometry.roomLabelAnchors[room.id] ??
          Offset(
            rect.center.dx,
            rect.bottom - math.min(0.62, rect.height * 0.14),
          );
      final at = _project(anchor.dx, anchor.dy);
      canvas.save();
      canvas.translate(at.dx, at.dy);
      canvas.transform(matrix);
      painter.paint(canvas, Offset(-painter.width / 2, -painter.height / 2));
      canvas.restore();
      painter.dispose();
    }
  }

  // ---------------------------------------------------------------------------
  // Cache Picture tĩnh theo (tileWidth, origin, scheme, status, isDark, highContrast)
  // ---------------------------------------------------------------------------

  static _CachedPictures? _getCachedPictures(_PictureCacheKey key) {
    final existing = _pictureCache.remove(key);
    if (existing != null) {
      _pictureCache[key] = existing;
    }
    return existing;
  }

  static void _storeCachedPictures(
    _PictureCacheKey key,
    _CachedPictures created,
  ) {
    final replaced = _pictureCache.remove(key);
    replaced?.dispose();
    _pictureCache[key] = created;
    while (_pictureCache.length > _maxCachedPictures) {
      final oldestKey = _pictureCache.keys.first;
      final evicted = _pictureCache.remove(oldestKey);
      evicted?.dispose();
    }
  }

  static int _coldBuildViewCount = 0;

  /// View Văn phòng gọi khi hiện ra: tiếp tục lượt dựng cache đang tạm dừng.
  static void attachColdBuildView() {
    _coldBuildViewCount++;
    _scheduleNextStep();
  }

  /// View Văn phòng gọi khi bị huỷ: không còn ai vẽ thì tạm dừng lượt dựng
  /// (huỷ callback khung đang chờ, giữ nguyên tiến độ để lần mở sau chạy tiếp).
  static void detachColdBuildView() {
    if (_coldBuildViewCount > 0) _coldBuildViewCount--;
    if (_coldBuildViewCount > 0) return;
    final callbackId = _scheduledCallbackId;
    if (callbackId != null) {
      _scheduledCallbackId = null;
      SchedulerBinding.instance.cancelFrameCallbackWithId(callbackId);
    }
  }

  static void _cancelActiveBuild() {
    _activeGeneration++;
    final callbackId = _scheduledCallbackId;
    if (callbackId != null) {
      _scheduledCallbackId = null;
      SchedulerBinding.instance.cancelFrameCallbackWithId(callbackId);
    }
    final active = _activeBuild;
    _activeBuild = null;
    active?.dispose();
  }

  _ColdBuildState _ensureActiveBuild(_PictureCacheKey key) {
    final current = _activeBuild;
    if (current != null && current.key == key) {
      _scheduleNextStep();
      return current;
    }
    if (current != null) {
      _cancelActiveBuild();
    }
    final created = _ColdBuildState(
      key: key,
      generation: _activeGeneration,
      layout: layout,
      origin: origin,
      scheme: scheme,
      status: status,
      isDark: isDark,
      highContrast: highContrast,
      initialGeometry: _cachedGeometryIfMatches(layout),
    );
    _activeBuild = created;
    _scheduleNextStep();
    return created;
  }

  static void _scheduleNextStep() {
    if (_scheduledCallbackId != null || _activeBuild == null) return;
    _scheduledCallbackId = SchedulerBinding.instance.scheduleFrameCallback(
      _runColdBuildStep,
    );
  }

  static void _runColdBuildStep(Duration _) {
    _scheduledCallbackId = null;
    final build = _activeBuild;
    if (build == null || build.generation != _activeGeneration) return;

    final painter = OfficeFloorPainter(
      layout: build.layout,
      origin: build.origin,
      scheme: build.scheme,
      status: build.status,
      isDark: build.isDark,
      highContrast: build.highContrast,
    );

    switch (build.stage) {
      case _ColdBuildStage.geometry:
        build.geometry = _resolveGeometry(build.layout);
        build.completedSteps++;
        build.stage = _ColdBuildStage.floorBase;

      case _ColdBuildStage.floorBase:
        final geometry = build.geometry ??= _resolveGeometry(build.layout);
        final floorRecorder = ui.PictureRecorder();
        final floorCanvas = Canvas(floorRecorder);
        painter._recordFloorBase(
          floorCanvas,
          geometry,
          build.iso,
          build.kit,
          build.palette,
          build.theme,
        );
        build.floorBase = floorRecorder.endRecording();
        build.completedSteps++;

        final nodeCount = geometry.sortedScene3d.length;
        build.totalBatches = nodeCount == 0
            ? 0
            : math.min(_sceneBatchCount, nodeCount);
        build.nextBatchIndex = 0;
        if (!build.highContrast) {
          build.stage = _ColdBuildStage.shadows;
        } else if (build.totalBatches > 0) {
          build.stage = _ColdBuildStage.sceneBatch;
        } else {
          _finalizeColdBuild(build);
          return;
        }

      case _ColdBuildStage.shadows:
        final geometry = build.geometry ??= _resolveGeometry(build.layout);
        final shadowRecorder = ui.PictureRecorder();
        final shadowCanvas = Canvas(shadowRecorder);
        painter._paintWallGroundShadows(
          shadowCanvas,
          geometry,
          build.iso,
          build.palette,
        );
        build.shadows = shadowRecorder.endRecording();
        build.completedSteps++;
        if (build.totalBatches > 0) {
          build.stage = _ColdBuildStage.sceneBatch;
        } else {
          _finalizeColdBuild(build);
          return;
        }

      case _ColdBuildStage.sceneBatch:
        final geometry = build.geometry ??= _resolveGeometry(build.layout);
        final nodes = geometry.sortedScene3d;
        final batchCount = build.totalBatches;
        final batchIndex = build.nextBatchIndex;
        final start = (nodes.length * batchIndex) ~/ batchCount;
        final end = (nodes.length * (batchIndex + 1)) ~/ batchCount;

        final batchRecorder = ui.PictureRecorder();
        final batchCanvas = Canvas(batchRecorder);
        for (var i = start; i < end; i++) {
          painter._paintSceneNode(
            batchCanvas,
            nodes[i],
            build.iso,
            build.kit,
            build.palette,
            build.theme,
          );
        }
        build.completedBatches.add(batchRecorder.endRecording());
        build.nextBatchIndex++;
        build.completedSteps++;

        if (build.nextBatchIndex >= batchCount) {
          _finalizeColdBuild(build);
          return;
        }

      case _ColdBuildStage.done:
        _finalizeColdBuild(build);
        return;
    }

    _coldBuildProgress.value++;
    _scheduleNextStep();
  }

  static void _finalizeColdBuild(_ColdBuildState build) {
    if (build.generation != _activeGeneration ||
        !identical(_activeBuild, build)) {
      return;
    }
    final floorPicture = build.floorBase;
    if (floorPicture == null) {
      _cancelActiveBuild();
      return;
    }
    build.floorBase = null;

    final sceneRecorder = ui.PictureRecorder();
    final sceneCanvas = Canvas(sceneRecorder);
    final shadows = build.shadows;
    if (shadows != null) {
      sceneCanvas.drawPicture(shadows);
    }
    for (final batch in build.completedBatches) {
      sceneCanvas.drawPicture(batch);
    }
    final scenePicture = sceneRecorder.endRecording();

    shadows?.dispose();
    build.shadows = null;
    for (final batch in build.completedBatches) {
      batch.dispose();
    }
    build.completedBatches.clear();

    build.stage = _ColdBuildStage.done;
    _activeBuild = null;

    _storeCachedPictures(
      build.key,
      _CachedPictures(floorBase: floorPicture, scene3d: scenePicture),
    );
    _coldBuildProgress.value++;
  }

  _CachedPictures _resolvePictures(
    _FloorGeometryCache geometry, {
    _PictureCacheKey? key,
  }) {
    final resolvedKey = key ?? _cacheKey();
    final existing = _getCachedPictures(resolvedKey);
    if (existing != null) {
      return existing;
    }
    if (_activeBuild?.key == resolvedKey) {
      _cancelActiveBuild();
    }

    final palette = OfficePalette(
      scheme: scheme,
      status: status,
      isDark: isDark,
      highContrast: highContrast,
    );
    final theme = _ArchitecturalColors(
      scheme: scheme,
      status: status,
      palette: palette,
      isDark: isDark,
      highContrast: highContrast,
    );
    final iso = OfficeIsoPrimitives(project: _project);
    final kit = OfficeFurniturePainterKit(project: _project, palette: palette);

    // Picture 1: móng chữ L, bệ, sàn theo chất liệu, bậc cửa, decal sàn.
    final floorRecorder = ui.PictureRecorder();
    final floorCanvas = Canvas(floorRecorder);
    _recordFloorBase(floorCanvas, geometry, iso, kit, palette, theme);
    final floorPicture = floorRecorder.endRecording();

    // Picture 2: bóng tường trên sàn, tường đặc/kính/cửa sổ, khung cửa và nội thất.
    final sceneRecorder = ui.PictureRecorder();
    final sceneCanvas = Canvas(sceneRecorder);
    _recordScene3d(sceneCanvas, geometry, iso, kit, palette, theme);
    final scenePicture = sceneRecorder.endRecording();

    final created = _CachedPictures(
      floorBase: floorPicture,
      scene3d: scenePicture,
    );
    _storeCachedPictures(resolvedKey, created);
    return created;
  }

  // ---------------------------------------------------------------------------
  // Ghi lớp nền: móng chữ L, bệ chân đế, sàn từng phòng và decal sàn
  // ---------------------------------------------------------------------------

  void _recordFloorBase(
    Canvas canvas,
    _FloorGeometryCache geometry,
    OfficeIsoPrimitives iso,
    OfficeFurniturePainterKit kit,
    OfficePalette palette,
    _ArchitecturalColors theme,
  ) {
    _paintLFoundationAndPlinth(canvas, geometry, iso, theme);
    _paintAllFloors(canvas, iso, palette, theme);
    _paintDoorThresholds(canvas, geometry, iso, palette, theme);

    // Decal sàn (thảm, thảm cửa) vẽ trước nội thất.
    for (final decal in geometry.floorDecals) {
      kit.paint(canvas, decal);
    }
  }

  void _paintLFoundationAndPlinth(
    Canvas canvas,
    _FloorGeometryCache geometry,
    OfficeIsoPrimitives iso,
    _ArchitecturalColors theme,
  ) {
    final outerPoly = geometry.outerPlinthPolygon;

    // Bóng nền móng nhiều tầng không dùng hiệu ứng làm mờ.
    if (!highContrast) {
      final shadowSteps = <({double dy, double expand, double alpha})>[
        (dy: 16.0, expand: 0.24, alpha: isDark ? 0.14 : 0.05),
        (dy: 10.0, expand: 0.14, alpha: isDark ? 0.22 : 0.08),
        (dy: 5.0, expand: 0.06, alpha: isDark ? 0.30 : 0.12),
      ];
      final fillPaint = Paint()..style = PaintingStyle.fill;
      for (final step in shadowSteps) {
        fillPaint.color = scheme.shadow.withValues(alpha: step.alpha);
        final path = Path();
        for (var i = 0; i < outerPoly.length; i++) {
          final v = outerPoly[i];
          final p =
              _project(v.dx, v.dy, -_slabDepth) +
              Offset(step.expand * 8, step.dy);
          if (i == 0) {
            path.moveTo(p.dx, p.dy);
          } else {
            path.lineTo(p.dx, p.dy);
          }
        }
        path.close();
        canvas.drawPath(path, fillPaint);
      }
    }

    // Mặt trên bệ nền (phủ kín viền dưới chân tường ngoài).
    iso.drawPolygon3D(canvas, [
      for (final v in outerPoly) (x: v.dx, y: v.dy, z: 0.0),
    ], fill: theme.plinthTop);

    // Độ dày bệ chân đế chữ L ở các cạnh hướng về người xem.
    final trimTop = -_slabDepth + 0.11;
    for (final edge in geometry.plinthVisibleEdges) {
      final faceColor = edge.isLeftFacing
          ? theme.plinthLeft
          : theme.plinthRight;
      final trimColor = edge.isLeftFacing
          ? theme.plinthTrimLeft
          : theme.plinthTrimRight;
      iso.drawVerticalQuad(
        canvas,
        edge.a,
        edge.b,
        trimTop,
        0.0,
        fill: faceColor,
      );
      iso.drawVerticalQuad(
        canvas,
        edge.a,
        edge.b,
        -_slabDepth,
        trimTop,
        fill: trimColor,
      );
      // Đường chỉ mép trên và mép dưới bệ chân đế.
      iso.drawLine3D(
        canvas,
        edge.a.dx,
        edge.a.dy,
        0.0,
        edge.b.dx,
        edge.b.dy,
        0.0,
        color: theme.plinthHighlight,
        strokeWidth: highContrast ? 1.4 : 0.9,
      );
      iso.drawLine3D(
        canvas,
        edge.a.dx,
        edge.a.dy,
        -_slabDepth,
        edge.b.dx,
        edge.b.dy,
        -_slabDepth,
        color: theme.wallOutline,
        strokeWidth: highContrast ? 1.4 : 0.85,
      );
    }

    // Gờ đứng ở các góc lồi của bệ chân đế.
    for (final corner in geometry.plinthVerticalCorners) {
      iso.drawLine3D(
        canvas,
        corner.dx,
        corner.dy,
        -_slabDepth,
        corner.dx,
        corner.dy,
        0.0,
        color: theme.wallOutline,
        strokeWidth: highContrast ? 1.3 : 0.85,
      );
    }
  }

  void _paintAllFloors(
    Canvas canvas,
    OfficeIsoPrimitives iso,
    OfficePalette palette,
    _ArchitecturalColors theme,
  ) {
    final allAreas = [...layout.halls, ...layout.rooms];
    for (final area in allAreas) {
      final baseFill = theme.floorBaseFor(area);
      final seamColor = theme.floorSeamFor(area.floor);
      final rect = area.rect;

      // Lớp nền sàn chính.
      iso.drawFloorRect(canvas, rect, fill: baseFill);

      // Chất liệu bề mặt sàn theo OfficeFloorMaterial.
      switch (area.floor) {
        case OfficeFloorMaterial.carpet:
          _paintCarpetTexture(canvas, iso, rect, baseFill, seamColor);
        case OfficeFloorMaterial.wood:
          _paintWoodPlanks(canvas, iso, rect, baseFill, seamColor);
        case OfficeFloorMaterial.tile:
          _paintCheckerTile(canvas, iso, rect, baseFill, seamColor);
        case OfficeFloorMaterial.rug:
          _paintRugFloor(canvas, iso, rect, baseFill, seamColor);
        case OfficeFloorMaterial.concrete:
          _paintConcreteSlabs(canvas, iso, rect, baseFill, seamColor);
      }

      // Viền chân tường (baseboard / room border) bao quanh từng khu vực.
      final borderPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = highContrast ? 1.35 : 0.85
        ..color = highContrast
            ? palette.outline
            : scheme.outlineVariant.withValues(alpha: isDark ? 0.50 : 0.65);
      canvas.drawPath(iso.floorRectPath(rect), borderPaint);
    }
  }

  void _paintCarpetTexture(
    Canvas canvas,
    OfficeIsoPrimitives iso,
    Rect rect,
    Color baseFill,
    Color seamColor,
  ) {
    final altFill = _shiftLightness(
      baseFill,
      isDark ? 0.022 : -0.022,
      highContrast: highContrast,
    );
    final fillPaint = Paint()..color = altFill;
    final x0 = rect.left.floor();
    final y0 = rect.top.floor();
    for (var x = rect.left; x < rect.right - _eps; x += 1.0) {
      final nx = math.min(x + 1.0, rect.right);
      final ix = x.floor() - x0;
      for (var y = rect.top; y < rect.bottom - _eps; y += 1.0) {
        final ny = math.min(y + 1.0, rect.bottom);
        final iy = y.floor() - y0;
        if ((ix + iy).isEven) continue;
        canvas.drawPath(
          iso.floorRectPath(Rect.fromLTRB(x, y, nx, ny)),
          fillPaint,
        );
      }
    }

    final seam = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = highContrast ? 0.8 : 0.55
      ..color = seamColor;
    for (var x = rect.left + 1.0; x < rect.right - _eps; x += 1.0) {
      canvas.drawLine(_project(x, rect.top), _project(x, rect.bottom), seam);
    }
    for (var y = rect.top + 1.0; y < rect.bottom - _eps; y += 1.0) {
      canvas.drawLine(_project(rect.left, y), _project(rect.right, y), seam);
    }
  }

  void _paintWoodPlanks(
    Canvas canvas,
    OfficeIsoPrimitives iso,
    Rect rect,
    Color baseFill,
    Color seamColor,
  ) {
    const plankW = 0.5;
    const plankLen = 2.5;
    final toneA = _shiftLightness(
      baseFill,
      isDark ? 0.028 : -0.024,
      highContrast: highContrast,
    );
    final toneB = _shiftLightness(
      baseFill,
      isDark ? -0.022 : 0.020,
      highContrast: highContrast,
    );
    final paintA = Paint()..color = toneA;
    final paintB = Paint()..color = toneB;
    final seam = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = highContrast ? 0.85 : 0.6
      ..color = seamColor;

    var rowIndex = 0;
    for (var y = rect.top; y < rect.bottom - _eps; y += plankW) {
      final ny = math.min(y + plankW, rect.bottom);
      final stagger = (rowIndex % 3) * 0.85;
      var x = rect.left;
      var colIndex = 0;
      while (x < rect.right - _eps) {
        final nextJoint = colIndex == 0
            ? rect.left + plankLen - stagger
            : x + plankLen;
        final nx = math.min(nextJoint, rect.right);
        final hash = (rowIndex * 7 + colIndex * 3) % 3;
        if (hash == 1) {
          canvas.drawPath(
            iso.floorRectPath(Rect.fromLTRB(x, y, nx, ny)),
            paintA,
          );
        } else if (hash == 2) {
          canvas.drawPath(
            iso.floorRectPath(Rect.fromLTRB(x, y, nx, ny)),
            paintB,
          );
        }
        if (nx < rect.right - _eps) {
          canvas.drawLine(_project(nx, y), _project(nx, ny), seam);
        }
        x = nx;
        colIndex++;
      }
      if (ny < rect.bottom - _eps) {
        canvas.drawLine(
          _project(rect.left, ny),
          _project(rect.right, ny),
          seam,
        );
      }
      rowIndex++;
    }
  }

  void _paintCheckerTile(
    Canvas canvas,
    OfficeIsoPrimitives iso,
    Rect rect,
    Color baseFill,
    Color seamColor,
  ) {
    const step = 0.75;
    final altFill = _shiftLightness(
      baseFill,
      isDark ? 0.045 : -0.042,
      highContrast: highContrast,
    );
    final altPaint = Paint()..color = altFill;
    final grout = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = highContrast ? 0.95 : 0.65
      ..color = seamColor;

    var ix = 0;
    for (var x = rect.left; x < rect.right - _eps; x += step) {
      final nx = math.min(x + step, rect.right);
      var iy = 0;
      for (var y = rect.top; y < rect.bottom - _eps; y += step) {
        final ny = math.min(y + step, rect.bottom);
        if ((ix + iy).isOdd) {
          canvas.drawPath(
            iso.floorRectPath(Rect.fromLTRB(x, y, nx, ny)),
            altPaint,
          );
        }
        iy++;
      }
      if (nx < rect.right - _eps) {
        canvas.drawLine(
          _project(nx, rect.top),
          _project(nx, rect.bottom),
          grout,
        );
      }
      ix++;
    }
    for (var y = rect.top + step; y < rect.bottom - _eps; y += step) {
      canvas.drawLine(_project(rect.left, y), _project(rect.right, y), grout);
    }
  }

  void _paintRugFloor(
    Canvas canvas,
    OfficeIsoPrimitives iso,
    Rect rect,
    Color baseFill,
    Color seamColor,
  ) {
    final inset = rect.deflate(
      math.min(0.35, math.min(rect.width, rect.height) * 0.15),
    );
    iso.drawFloorRect(
      canvas,
      inset,
      fill: _shiftLightness(
        baseFill,
        isDark ? 0.04 : -0.03,
        highContrast: highContrast,
      ),
      stroke: seamColor,
      strokeWidth: highContrast ? 1.2 : 0.85,
    );
  }

  void _paintConcreteSlabs(
    Canvas canvas,
    OfficeIsoPrimitives iso,
    Rect rect,
    Color baseFill,
    Color seamColor,
  ) {
    const slab = 2.0;
    final altFill = _shiftLightness(
      baseFill,
      isDark ? 0.016 : -0.014,
      highContrast: highContrast,
    );
    final altPaint = Paint()..color = altFill;
    final joint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = highContrast ? 0.95 : 0.65
      ..color = seamColor;

    var ix = 0;
    for (var x = rect.left; x < rect.right - _eps; x += slab) {
      final nx = math.min(x + slab, rect.right);
      var iy = 0;
      for (var y = rect.top; y < rect.bottom - _eps; y += slab) {
        final ny = math.min(y + slab, rect.bottom);
        if ((ix + iy).isOdd) {
          canvas.drawPath(
            iso.floorRectPath(Rect.fromLTRB(x, y, nx, ny)),
            altPaint,
          );
        }
        iy++;
      }
      if (nx < rect.right - _eps) {
        canvas.drawLine(
          _project(nx, rect.top),
          _project(nx, rect.bottom),
          joint,
        );
      }
      ix++;
    }
    for (var y = rect.top + slab; y < rect.bottom - _eps; y += slab) {
      canvas.drawLine(_project(rect.left, y), _project(rect.right, y), joint);
    }
  }

  void _paintDoorThresholds(
    Canvas canvas,
    _FloorGeometryCache geometry,
    OfficeIsoPrimitives iso,
    OfficePalette palette,
    _ArchitecturalColors theme,
  ) {
    for (final door in geometry.roomDoors) {
      final halfW = door.width / 2;
      const depthHalf = 0.11;
      final rect = door.isHorizontal
          ? Rect.fromLTRB(
              door.point.dx - halfW,
              door.point.dy - depthHalf,
              door.point.dx + halfW,
              door.point.dy + depthHalf,
            )
          : Rect.fromLTRB(
              door.point.dx - depthHalf,
              door.point.dy - halfW,
              door.point.dx + depthHalf,
              door.point.dy + halfW,
            );
      iso.drawFloorRect(
        canvas,
        rect,
        fill: door.isGlass ? palette.metalLight.top : palette.woodWarm.top,
        stroke: theme.wallOutline,
        strokeWidth: highContrast ? 1.1 : 0.7,
      );
    }
  }

  // ---------------------------------------------------------------------------
  // Ghi lớp 3D: bóng chân tường + tường dày/kính/cửa sổ/khung cửa + nội thất
  // ---------------------------------------------------------------------------

  void _recordScene3d(
    Canvas canvas,
    _FloorGeometryCache geometry,
    OfficeIsoPrimitives iso,
    OfficeFurniturePainterKit kit,
    OfficePalette palette,
    _ArchitecturalColors theme,
  ) {
    // Bóng mềm dưới chân tường (không dùng hiệu ứng làm mờ nền).
    if (!highContrast) {
      _paintWallGroundShadows(canvas, geometry, iso, palette);
    }

    // Vẽ từng phần tử 3D theo thứ tự độ sâu tô-pô đã tính sẵn một lần.
    for (final node in geometry.sortedScene3d) {
      _paintSceneNode(canvas, node, iso, kit, palette, theme);
    }
  }

  void _paintSceneNode(
    Canvas canvas,
    _Scene3DNode node,
    OfficeIsoPrimitives iso,
    OfficeFurniturePainterKit kit,
    OfficePalette palette,
    _ArchitecturalColors theme,
  ) {
    switch (node) {
      case _WallChunkNode(:final chunk):
        _paintWallChunk(canvas, chunk, iso, palette, theme);
      case _DoorJambNode(:final jamb):
        _paintDoorJamb(canvas, jamb, iso, palette, theme);
      case _FurnitureNode(:final item):
        kit.paint(canvas, item);
    }
  }

  void _paintWallGroundShadows(
    Canvas canvas,
    _FloorGeometryCache geometry,
    OfficeIsoPrimitives iso,
    OfficePalette palette,
  ) {
    final outerPaint = Paint()..color = palette.shadowOuter;
    final innerPaint = Paint()..color = palette.shadowInner;
    // Cắt bóng gọn trong phạm vi mặt bằng chữ L để không tràn ra ngoài bệ.
    canvas.save();
    final clipPath = Path();
    final innerL = geometry.innerFloorPolygon;
    for (var i = 0; i < innerL.length; i++) {
      final p = _project(innerL[i].dx, innerL[i].dy);
      if (i == 0) {
        clipPath.moveTo(p.dx, p.dy);
      } else {
        clipPath.lineTo(p.dx, p.dy);
      }
    }
    clipPath.close();
    canvas.clipPath(clipPath);

    for (final chunk in geometry.wallChunks) {
      if (chunk.isExteriorFront) continue;
      final shadowReach = chunk.kind == OfficeWallKind.glass ? 0.22 : 0.34;
      final innerReach = shadowReach * 0.45;
      final r = chunk.boxRect;
      if (chunk.isHorizontal) {
        final outer = Rect.fromLTRB(
          r.left,
          r.bottom,
          r.right,
          r.bottom + shadowReach,
        );
        final inner = Rect.fromLTRB(
          r.left,
          r.bottom,
          r.right,
          r.bottom + innerReach,
        );
        canvas.drawPath(iso.floorRectPath(outer), outerPaint);
        canvas.drawPath(iso.floorRectPath(inner), innerPaint);
      } else {
        final outer = Rect.fromLTRB(
          r.right,
          r.top,
          r.right + shadowReach,
          r.bottom,
        );
        final inner = Rect.fromLTRB(
          r.right,
          r.top,
          r.right + innerReach,
          r.bottom,
        );
        canvas.drawPath(iso.floorRectPath(outer), outerPaint);
        canvas.drawPath(iso.floorRectPath(inner), innerPaint);
      }
    }
    canvas.restore();
  }

  void _paintWallChunk(
    Canvas canvas,
    _WallChunk chunk,
    OfficeIsoPrimitives iso,
    OfficePalette palette,
    _ArchitecturalColors theme,
  ) {
    switch (chunk.kind) {
      case OfficeWallKind.solid:
        _paintSolidWallChunk(canvas, chunk, iso, theme);
      case OfficeWallKind.glass:
        _paintGlassWallChunk(canvas, chunk, iso, palette, theme);
      case OfficeWallKind.window:
        _paintWindowWallChunk(canvas, chunk, iso, palette, theme);
    }
  }

  void _paintSolidWallChunk(
    Canvas canvas,
    _WallChunk chunk,
    OfficeIsoPrimitives iso,
    _ArchitecturalColors theme,
  ) {
    final r = chunk.boxRect;
    final h = chunk.height;
    final mat = chunk.isExteriorFront ? theme.wallFrontMat : theme.wallMat;

    // Mặt trước-trái (y = r.bottom)
    final drawFrontLeft = chunk.isHorizontal || !chunk.joinEnd;
    if (drawFrontLeft) {
      iso.drawVerticalQuad(
        canvas,
        Offset(r.left, r.bottom),
        Offset(r.right, r.bottom),
        0,
        h,
        fill: mat.left,
      );
      // Dải len chân tường sáng nhẹ dọc mặt tường dài.
      if (chunk.isHorizontal) {
        iso.drawVerticalQuad(
          canvas,
          Offset(r.left, r.bottom),
          Offset(r.right, r.bottom),
          0,
          0.11,
          fill: theme.baseboardLeft,
        );
      }
    }

    // Mặt trước-phải (x = r.right)
    final drawFrontRight = !chunk.isHorizontal || !chunk.joinEnd;
    if (drawFrontRight) {
      iso.drawVerticalQuad(
        canvas,
        Offset(r.right, r.top),
        Offset(r.right, r.bottom),
        0,
        h,
        fill: mat.right,
      );
      if (!chunk.isHorizontal) {
        iso.drawVerticalQuad(
          canvas,
          Offset(r.right, r.top),
          Offset(r.right, r.bottom),
          0,
          0.11,
          fill: theme.baseboardRight,
        );
      }
    }

    // Mặt trên dày của tường.
    iso.drawFloorRect(canvas, r, z: h, fill: mat.top);

    // Đường viền kiến trúc (bỏ nét cắt ở điểm nối tiếp của cùng đoạn tường).
    final outline = theme.wallOutline;
    final sw = highContrast ? 1.35 : 0.85;
    final topCapOutline = theme.wallTopEdge;
    if (chunk.isHorizontal) {
      // Cạnh trên dài trước & sau.
      iso.drawLine3D(
        canvas,
        r.left,
        r.top,
        h,
        r.right,
        r.top,
        h,
        color: topCapOutline,
        strokeWidth: sw,
      );
      iso.drawLine3D(
        canvas,
        r.left,
        r.bottom,
        h,
        r.right,
        r.bottom,
        h,
        color: outline,
        strokeWidth: sw,
      );
      // Chân tường trước.
      iso.drawLine3D(
        canvas,
        r.left,
        r.bottom,
        0,
        r.right,
        r.bottom,
        0,
        color: outline,
        strokeWidth: sw * 0.85,
      );
      // Cạnh đứng ở hai đầu không nối tiếp.
      if (!chunk.joinStart) {
        iso.drawLine3D(
          canvas,
          r.left,
          r.top,
          h,
          r.left,
          r.bottom,
          h,
          color: outline,
          strokeWidth: sw,
        );
        iso.drawLine3D(
          canvas,
          r.left,
          r.bottom,
          0,
          r.left,
          r.bottom,
          h,
          color: outline,
          strokeWidth: sw,
        );
      }
      if (!chunk.joinEnd) {
        iso.drawLine3D(
          canvas,
          r.right,
          r.top,
          h,
          r.right,
          r.bottom,
          h,
          color: outline,
          strokeWidth: sw,
        );
        iso.drawLine3D(
          canvas,
          r.right,
          r.bottom,
          0,
          r.right,
          r.bottom,
          h,
          color: outline,
          strokeWidth: sw,
        );
        iso.drawLine3D(
          canvas,
          r.right,
          r.top,
          0,
          r.right,
          r.top,
          h,
          color: outline,
          strokeWidth: sw * 0.85,
        );
        iso.drawLine3D(
          canvas,
          r.right,
          r.top,
          0,
          r.right,
          r.bottom,
          0,
          color: outline,
          strokeWidth: sw * 0.85,
        );
      }
    } else {
      iso.drawLine3D(
        canvas,
        r.left,
        r.top,
        h,
        r.left,
        r.bottom,
        h,
        color: topCapOutline,
        strokeWidth: sw,
      );
      iso.drawLine3D(
        canvas,
        r.right,
        r.top,
        h,
        r.right,
        r.bottom,
        h,
        color: outline,
        strokeWidth: sw,
      );
      iso.drawLine3D(
        canvas,
        r.right,
        r.top,
        0,
        r.right,
        r.bottom,
        0,
        color: outline,
        strokeWidth: sw * 0.85,
      );
      if (!chunk.joinStart) {
        iso.drawLine3D(
          canvas,
          r.left,
          r.top,
          h,
          r.right,
          r.top,
          h,
          color: outline,
          strokeWidth: sw,
        );
        iso.drawLine3D(
          canvas,
          r.right,
          r.top,
          0,
          r.right,
          r.top,
          h,
          color: outline,
          strokeWidth: sw,
        );
      }
      if (!chunk.joinEnd) {
        iso.drawLine3D(
          canvas,
          r.left,
          r.bottom,
          h,
          r.right,
          r.bottom,
          h,
          color: outline,
          strokeWidth: sw,
        );
        iso.drawLine3D(
          canvas,
          r.right,
          r.bottom,
          0,
          r.right,
          r.bottom,
          h,
          color: outline,
          strokeWidth: sw,
        );
        iso.drawLine3D(
          canvas,
          r.left,
          r.bottom,
          0,
          r.left,
          r.bottom,
          h,
          color: outline,
          strokeWidth: sw * 0.85,
        );
        iso.drawLine3D(
          canvas,
          r.left,
          r.bottom,
          0,
          r.right,
          r.bottom,
          0,
          color: outline,
          strokeWidth: sw * 0.85,
        );
      }
    }
  }

  void _paintGlassWallChunk(
    Canvas canvas,
    _WallChunk chunk,
    OfficeIsoPrimitives iso,
    OfficePalette palette,
    _ArchitecturalColors theme,
  ) {
    final r = chunk.boxRect;
    final h = chunk.height;
    const trackH = 0.09;
    final topRailBottom = h - 0.08;
    final frameMat = palette.metalLight;
    final darkFrame = palette.metalDark;

    // 1. Nẹp chân nhôm dưới sàn.
    iso.drawBox(
      canvas,
      rect: r,
      bottomZ: 0.0,
      topZ: trackH,
      material: darkFrame,
      strokeColor: theme.wallOutline,
      strokeWidth: highContrast ? 1.0 : 0.65,
      drawLeft: chunk.isHorizontal || !chunk.joinEnd,
      drawRight: !chunk.isHorizontal || !chunk.joinEnd,
    );

    // 2. Tấm kính màu trong suốt (đục khi highContrast) kèm vạch phản chiếu chéo.
    final glassFill = palette.glassFill;
    final sheen = palette.glassHighlight;
    final paneCenterY = (r.top + r.bottom) / 2;
    final paneCenterX = (r.left + r.right) / 2;
    if (chunk.isHorizontal) {
      iso.drawVerticalQuad(
        canvas,
        Offset(r.left, paneCenterY),
        Offset(r.right, paneCenterY),
        trackH,
        topRailBottom,
        fill: glassFill,
      );
      _paintGlassReflectionStreaks(
        canvas,
        iso,
        isHorizontal: true,
        fixedCoord: paneCenterY,
        start: r.left,
        end: r.right,
        z0: trackH,
        z1: topRailBottom,
        color: sheen,
      );
      // Khung đố đứng mỗi 2 ô lưới + hai đầu đoạn kính.
      for (final x in _mullionPositions(
        chunk.rawStart,
        chunk.rawEnd,
        chunk.joinStart,
        chunk.joinEnd,
      )) {
        iso.drawLine3D(
          canvas,
          x,
          paneCenterY,
          trackH,
          x,
          paneCenterY,
          topRailBottom,
          color: darkFrame.top,
          strokeWidth: highContrast ? 2.2 : 1.5,
        );
      }
      // Nẹp ngang giữa tầm mắt cho tường kính cao.
      if (h > 1.1) {
        iso.drawLine3D(
          canvas,
          r.left,
          paneCenterY,
          trackH + (topRailBottom - trackH) * 0.52,
          r.right,
          paneCenterY,
          trackH + (topRailBottom - trackH) * 0.52,
          color: sheen,
          strokeWidth: highContrast ? 1.4 : 0.9,
        );
      }
    } else {
      iso.drawVerticalQuad(
        canvas,
        Offset(paneCenterX, r.top),
        Offset(paneCenterX, r.bottom),
        trackH,
        topRailBottom,
        fill: glassFill,
      );
      _paintGlassReflectionStreaks(
        canvas,
        iso,
        isHorizontal: false,
        fixedCoord: paneCenterX,
        start: r.top,
        end: r.bottom,
        z0: trackH,
        z1: topRailBottom,
        color: sheen,
      );
      for (final y in _mullionPositions(
        chunk.rawStart,
        chunk.rawEnd,
        chunk.joinStart,
        chunk.joinEnd,
      )) {
        iso.drawLine3D(
          canvas,
          paneCenterX,
          y,
          trackH,
          paneCenterX,
          y,
          topRailBottom,
          color: darkFrame.right,
          strokeWidth: highContrast ? 2.2 : 1.5,
        );
      }
      if (h > 1.1) {
        iso.drawLine3D(
          canvas,
          paneCenterX,
          r.top,
          trackH + (topRailBottom - trackH) * 0.52,
          paneCenterX,
          r.bottom,
          trackH + (topRailBottom - trackH) * 0.52,
          color: sheen,
          strokeWidth: highContrast ? 1.4 : 0.9,
        );
      }
    }

    // 3. Thanh nẹp nhôm trên đỉnh tường kính.
    iso.drawBox(
      canvas,
      rect: r,
      bottomZ: topRailBottom,
      topZ: h,
      material: frameMat,
      strokeColor: theme.wallOutline,
      strokeWidth: highContrast ? 1.2 : 0.75,
      drawLeft: chunk.isHorizontal || !chunk.joinEnd,
      drawRight: !chunk.isHorizontal || !chunk.joinEnd,
    );
  }

  void _paintWindowWallChunk(
    Canvas canvas,
    _WallChunk chunk,
    OfficeIsoPrimitives iso,
    OfficePalette palette,
    _ArchitecturalColors theme,
  ) {
    final r = chunk.boxRect;
    final h = chunk.height;
    final isFront = chunk.isExteriorFront;
    final sillZ = isFront ? 0.24 : 0.42;
    final headZ = isFront ? h - 0.10 : h - 0.22;
    final mat = isFront ? theme.wallFrontMat : theme.wallMat;

    // 1. Phần tường dưới bệ cửa sổ.
    iso.drawBox(
      canvas,
      rect: r,
      bottomZ: 0.0,
      topZ: sillZ,
      material: mat,
      strokeColor: theme.wallOutline,
      strokeWidth: highContrast ? 1.2 : 0.8,
    );

    // 2. Bậu cửa sổ (sill) nhô nhẹ tạo độ sâu.
    iso.drawBox(
      canvas,
      rect: r.inflate(0.015),
      bottomZ: sillZ - 0.03,
      topZ: sillZ + 0.03,
      material: palette.metalLight,
      strokeColor: theme.wallOutline,
      strokeWidth: highContrast ? 1.1 : 0.7,
    );

    // 3. Khung kính cửa sổ + vạch phản chiếu + đố chia ô.
    final glassTop = headZ;
    final glassBottom = sillZ + 0.03;
    final midY = (r.top + r.bottom) / 2;
    final midX = (r.left + r.right) / 2;
    final span = chunk.isHorizontal ? r.width : r.height;

    if (chunk.isHorizontal) {
      iso.drawVerticalQuad(
        canvas,
        Offset(r.left, midY),
        Offset(r.right, midY),
        glassBottom,
        glassTop,
        fill: palette.glassFill,
        stroke: palette.metalDark.top,
        strokeWidth: highContrast ? 1.6 : 1.1,
      );
      _paintGlassReflectionStreaks(
        canvas,
        iso,
        isHorizontal: true,
        fixedCoord: midY,
        start: r.left,
        end: r.right,
        z0: glassBottom,
        z1: glassTop,
        color: palette.glassHighlight,
      );
      // Đố dọc chia cánh cửa sổ.
      final panes = span >= 2.2 ? 3 : (span >= 1.2 ? 2 : 1);
      for (var i = 1; i < panes; i++) {
        final mx = r.left + span * (i / panes);
        iso.drawLine3D(
          canvas,
          mx,
          midY,
          glassBottom,
          mx,
          midY,
          glassTop,
          color: palette.metalDark.top,
          strokeWidth: highContrast ? 1.8 : 1.25,
        );
      }
      // Hai trụ đứng khung cửa sổ ở hai mép.
      iso.drawLine3D(
        canvas,
        r.left,
        midY,
        glassBottom,
        r.left,
        midY,
        glassTop,
        color: palette.metalDark.top,
        strokeWidth: highContrast ? 2.0 : 1.4,
      );
      iso.drawLine3D(
        canvas,
        r.right,
        midY,
        glassBottom,
        r.right,
        midY,
        glassTop,
        color: palette.metalDark.top,
        strokeWidth: highContrast ? 2.0 : 1.4,
      );
    } else {
      iso.drawVerticalQuad(
        canvas,
        Offset(midX, r.top),
        Offset(midX, r.bottom),
        glassBottom,
        glassTop,
        fill: palette.glassFill,
        stroke: palette.metalDark.right,
        strokeWidth: highContrast ? 1.6 : 1.1,
      );
      _paintGlassReflectionStreaks(
        canvas,
        iso,
        isHorizontal: false,
        fixedCoord: midX,
        start: r.top,
        end: r.bottom,
        z0: glassBottom,
        z1: glassTop,
        color: palette.glassHighlight,
      );
      final panes = span >= 2.2 ? 3 : (span >= 1.2 ? 2 : 1);
      for (var i = 1; i < panes; i++) {
        final my = r.top + span * (i / panes);
        iso.drawLine3D(
          canvas,
          midX,
          my,
          glassBottom,
          midX,
          my,
          glassTop,
          color: palette.metalDark.right,
          strokeWidth: highContrast ? 1.8 : 1.25,
        );
      }
      iso.drawLine3D(
        canvas,
        midX,
        r.top,
        glassBottom,
        midX,
        r.top,
        glassTop,
        color: palette.metalDark.right,
        strokeWidth: highContrast ? 2.0 : 1.4,
      );
      iso.drawLine3D(
        canvas,
        midX,
        r.bottom,
        glassBottom,
        midX,
        r.bottom,
        glassTop,
        color: palette.metalDark.right,
        strokeWidth: highContrast ? 2.0 : 1.4,
      );
    }

    // 4. Lanh-tô tường / thanh trên đỉnh cửa sổ.
    iso.drawBox(
      canvas,
      rect: r,
      bottomZ: headZ,
      topZ: h,
      material: isFront ? palette.metalLight : mat,
      strokeColor: theme.wallOutline,
      strokeWidth: highContrast ? 1.25 : 0.85,
    );
  }

  /// Vẽ vạch phản chiếu chéo trên tấm kính (cắt gọn trong phạm vi tấm kính).
  void _paintGlassReflectionStreaks(
    Canvas canvas,
    OfficeIsoPrimitives iso, {
    required bool isHorizontal,
    required double fixedCoord,
    required double start,
    required double end,
    required double z0,
    required double z1,
    required Color color,
  }) {
    final span = end - start;
    if (span < 0.25 || z1 <= z0 + 0.1) return;
    final dz = z1 - z0;
    final streakCount = math.max(1, (span / 1.1).floor());
    final step = span / streakCount;

    for (var i = 0; i < streakCount; i++) {
      final a0 = start + i * step + step * 0.18;
      final a1 = math.min(end - 0.06, a0 + math.min(0.22, step * 0.24));
      final b0 = math.min(end - 0.06, a0 + math.min(0.32, step * 0.34));
      final b1 = math.min(end - 0.04, a1 + math.min(0.32, step * 0.34));
      if (a1 <= a0 + 0.02 || b1 <= b0 + 0.02) continue;
      final topZ = z1 - dz * 0.08;
      final botZ = z0 + dz * 0.12;
      if (isHorizontal) {
        iso.drawQuad3D(
          canvas,
          (x: a0, y: fixedCoord, z: botZ),
          (x: a1, y: fixedCoord, z: botZ),
          (x: b1, y: fixedCoord, z: topZ),
          (x: b0, y: fixedCoord, z: topZ),
          fill: color,
        );
      } else {
        iso.drawQuad3D(
          canvas,
          (x: fixedCoord, y: a0, z: botZ),
          (x: fixedCoord, y: a1, z: botZ),
          (x: fixedCoord, y: b1, z: topZ),
          (x: fixedCoord, y: b0, z: topZ),
          fill: color,
        );
      }
    }
  }

  List<double> _mullionPositions(
    double start,
    double end,
    bool joinStart,
    bool joinEnd,
  ) {
    final result = <double>[];
    if (!joinStart) result.add(start + 0.03);
    final first = ((start / 2.0).ceil()) * 2.0;
    for (var p = first; p < end - 0.25; p += 2.0) {
      if (p > start + 0.25) result.add(p);
    }
    if (!joinEnd) result.add(end - 0.03);
    return result;
  }

  void _paintDoorJamb(
    Canvas canvas,
    _DoorJamb jamb,
    OfficeIsoPrimitives iso,
    OfficePalette palette,
    _ArchitecturalColors theme,
  ) {
    final mat = jamb.isGlass ? palette.metalLight : palette.woodDark;
    iso.drawBox(
      canvas,
      rect: jamb.boxRect,
      bottomZ: 0.0,
      topZ: jamb.height,
      material: mat,
      strokeColor: theme.wallOutline,
      strokeWidth: highContrast ? 1.15 : 0.75,
    );
  }

  // ---------------------------------------------------------------------------
  // Tính hình học tĩnh & sắp xếp độ sâu tô-pô MỘT LẦN cho mỗi mặt bằng
  // ---------------------------------------------------------------------------

  static _FloorGeometryCache? _cachedGeometryIfMatches(OfficeLayout layout) {
    final cached = _geometryCache;
    if (cached != null &&
        cached.wallCount == layout.walls.length &&
        cached.furnitureCount == layout.furniture.length &&
        cached.roomCount == layout.rooms.length) {
      return cached;
    }
    return null;
  }

  static _FloorGeometryCache _resolveGeometry(OfficeLayout layout) {
    final cached = _cachedGeometryIfMatches(layout);
    if (cached != null) return cached;
    final built = _FloorGeometryCache.build(layout);
    _geometryCache = built;
    return built;
  }

  static Color _shiftLightness(
    Color color,
    double delta, {
    required bool highContrast,
  }) {
    final hsl = HSLColor.fromColor(color);
    final scaled = highContrast ? delta * 1.4 : delta;
    return hsl
        .withLightness((hsl.lightness + scaled).clamp(0.06, 0.96))
        .toColor();
  }

  @override
  bool shouldRepaint(covariant OfficeFloorPainter oldDelegate) =>
      oldDelegate.layout != layout ||
      oldDelegate.origin != origin ||
      oldDelegate.scheme != scheme ||
      oldDelegate.status != status ||
      oldDelegate.isDark != isDark ||
      oldDelegate.highContrast != highContrast ||
      oldDelegate.highlightedZone != highlightedZone ||
      oldDelegate.highlightedRoomId != highlightedRoomId ||
      oldDelegate.labelFontFamily != labelFontFamily ||
      !mapEquals(oldDelegate.zoneLabels, zoneLabels) ||
      oldDelegate.bake != bake ||
      oldDelegate.bakeLevel != bakeLevel ||
      oldDelegate.syncBuildForTest != syncBuildForTest;
}

// =============================================================================
// Bảng màu kiến trúc dẫn xuất hoàn toàn từ OfficePalette và theme
// =============================================================================

class _ArchitecturalColors {
  _ArchitecturalColors({
    required this.scheme,
    required this.status,
    required this.palette,
    required this.isDark,
    required this.highContrast,
  }) {
    // Tường đặc: mặt trên sáng nhất (cắt lớp kiến trúc), mặt trong sáng hơn mặt bên.
    final wallBase = isDark
        ? Color.lerp(
            scheme.surfaceContainerHighest,
            palette.plasticLight.top,
            0.40,
          )!
        : Color.lerp(
            scheme.surfaceContainerLowest,
            palette.plasticLight.top,
            0.62,
          )!;
    wallMat = IsoMaterial(
      top: _adjustLightness(wallBase, isDark ? 0.17 : 0.05),
      left: _adjustLightness(wallBase, isDark ? 0.04 : -0.04),
      right: _adjustLightness(wallBase, isDark ? -0.10 : -0.13),
    );
    wallFrontMat = IsoMaterial(
      top: _adjustLightness(wallBase, isDark ? 0.19 : 0.06),
      left: _adjustLightness(wallBase, isDark ? -0.01 : -0.07),
      right: _adjustLightness(wallBase, isDark ? -0.12 : -0.16),
    );
    baseboardLeft = _adjustLightness(wallMat.left, isDark ? -0.07 : -0.08);
    baseboardRight = _adjustLightness(wallMat.right, isDark ? -0.06 : -0.07);
    wallOutline = highContrast
        ? scheme.onSurface
        : Color.alphaBlend(
            scheme.outline.withValues(alpha: isDark ? 0.72 : 0.65),
            scheme.surfaceContainerLowest,
          );
    wallTopEdge = highContrast
        ? scheme.onSurface
        : Color.lerp(wallMat.top, wallOutline, 0.45)!;

    // Bệ chân đế chữ L.
    plinthTop = Color.lerp(
      scheme.surfaceContainerLowest,
      palette.plasticGray.right,
      isDark ? 0.28 : 0.20,
    )!;
    plinthLeft = Color.lerp(
      scheme.surfaceContainerLowest,
      palette.plasticGray.left,
      isDark ? 0.36 : 0.46,
    )!;
    plinthRight = Color.lerp(
      scheme.surfaceContainerLowest,
      palette.plasticGray.right,
      isDark ? 0.22 : 0.34,
    )!;
    plinthTrimLeft = Color.lerp(plinthLeft, palette.metalDark.right, 0.55)!;
    plinthTrimRight = Color.lerp(plinthRight, palette.metalDark.right, 0.68)!;
    plinthHighlight = Color.lerp(
      plinthLeft,
      scheme.onSurface,
      isDark ? 0.22 : 0.15,
    )!;
  }

  final ColorScheme scheme;
  final AppStatusColors status;
  final OfficePalette palette;
  final bool isDark;
  final bool highContrast;

  late final IsoMaterial wallMat;
  late final IsoMaterial wallFrontMat;
  late final Color baseboardLeft;
  late final Color baseboardRight;
  late final Color wallOutline;
  late final Color wallTopEdge;

  late final Color plinthTop;
  late final Color plinthLeft;
  late final Color plinthRight;
  late final Color plinthTrimLeft;
  late final Color plinthTrimRight;
  late final Color plinthHighlight;

  Color floorBaseFor(OfficeRoomDef room) {
    final materialBase = switch (room.floor) {
      OfficeFloorMaterial.carpet => Color.lerp(
        scheme.surfaceContainer,
        palette.plasticGray.top,
        isDark ? 0.22 : 0.22,
      )!,
      OfficeFloorMaterial.wood => Color.lerp(
        scheme.surfaceContainerHigh,
        palette.woodLight.top,
        isDark ? 0.28 : 0.38,
      )!,
      OfficeFloorMaterial.tile => Color.lerp(
        scheme.surfaceContainerHigh,
        palette.plasticLight.top,
        isDark ? 0.22 : 0.36,
      )!,
      OfficeFloorMaterial.rug => Color.lerp(
        scheme.surfaceContainerHigh,
        palette.rugs.first.top,
        isDark ? 0.32 : 0.36,
      )!,
      OfficeFloorMaterial.concrete => Color.lerp(
        scheme.surfaceContainerLow,
        palette.plasticGray.right,
        isDark ? 0.20 : 0.18,
      )!,
    };

    if (highContrast) return materialBase;

    // Tối sáng & sắc độ nhẹ theo từng chức năng phòng để phân khu rõ ràng.
    return switch (room.kind) {
      OfficeRoomKind.managerOffice => Color.alphaBlend(
        scheme.primary.withValues(alpha: isDark ? 0.08 : 0.06),
        materialBase,
      ),
      OfficeRoomKind.conference => Color.alphaBlend(
        scheme.secondary.withValues(alpha: isDark ? 0.09 : 0.07),
        materialBase,
      ),
      OfficeRoomKind.openPlan => _adjustLightness(
        materialBase,
        isDark ? -0.015 : 0.015,
      ),
      OfficeRoomKind.teamLead => Color.alphaBlend(
        scheme.primary.withValues(alpha: isDark ? 0.07 : 0.05),
        _adjustLightness(materialBase, isDark ? 0.02 : -0.01),
      ),
      OfficeRoomKind.qcLab => Color.alphaBlend(
        scheme.tertiary.withValues(alpha: isDark ? 0.10 : 0.07),
        materialBase,
      ),
      OfficeRoomKind.archive => Color.alphaBlend(
        status.success.withValues(alpha: isDark ? 0.07 : 0.05),
        materialBase,
      ),
      OfficeRoomKind.reception => Color.alphaBlend(
        status.warning.withValues(alpha: isDark ? 0.07 : 0.06),
        materialBase,
      ),
      OfficeRoomKind.pantry => Color.alphaBlend(
        status.warning.withValues(alpha: isDark ? 0.08 : 0.07),
        materialBase,
      ),
      OfficeRoomKind.restroom => Color.alphaBlend(
        scheme.primary.withValues(alpha: isDark ? 0.07 : 0.05),
        _adjustLightness(materialBase, isDark ? 0.03 : 0.02),
      ),
      OfficeRoomKind.serverRoom => _adjustLightness(
        materialBase,
        isDark ? -0.03 : -0.04,
      ),
      OfficeRoomKind.printRoom => _adjustLightness(
        materialBase,
        isDark ? 0.01 : -0.015,
      ),
      OfficeRoomKind.storage => _adjustLightness(
        materialBase,
        isDark ? -0.02 : -0.03,
      ),
      OfficeRoomKind.hall => _adjustLightness(
        materialBase,
        isDark ? 0.025 : 0.02,
      ),
    };
  }

  Color floorSeamFor(OfficeFloorMaterial material) {
    final alpha = switch (material) {
      OfficeFloorMaterial.carpet =>
        highContrast ? 0.60 : (isDark ? 0.24 : 0.30),
      OfficeFloorMaterial.wood => highContrast ? 0.65 : (isDark ? 0.30 : 0.34),
      OfficeFloorMaterial.tile => highContrast ? 0.72 : (isDark ? 0.34 : 0.42),
      OfficeFloorMaterial.rug => highContrast ? 0.68 : (isDark ? 0.32 : 0.38),
      OfficeFloorMaterial.concrete =>
        highContrast ? 0.62 : (isDark ? 0.26 : 0.34),
    };
    return scheme.outlineVariant.withValues(alpha: alpha);
  }

  static Color _adjustLightness(Color base, double delta) {
    final hsl = HSLColor.fromColor(base);
    return hsl
        .withLightness((hsl.lightness + delta).clamp(0.06, 0.96))
        .toColor();
  }
}

// =============================================================================
// Cache hình học & sắp xếp tô-pô 3D một lần theo mặt bằng
// =============================================================================

class _FloorGeometryCache {
  _FloorGeometryCache({
    required this.wallCount,
    required this.furnitureCount,
    required this.roomCount,
    required this.innerFloorPolygon,
    required this.outerPlinthPolygon,
    required this.plinthVisibleEdges,
    required this.plinthVerticalCorners,
    required this.roomDoors,
    required this.roomLabelAnchors,
    required this.floorDecals,
    required this.wallChunks,
    required this.sortedScene3d,
  });

  final int wallCount;
  final int furnitureCount;
  final int roomCount;
  final List<Offset> innerFloorPolygon;
  final List<Offset> outerPlinthPolygon;
  final List<_PlinthEdge> plinthVisibleEdges;
  final List<Offset> plinthVerticalCorners;
  final List<_RoomDoorInfo> roomDoors;
  final Map<String, Offset> roomLabelAnchors;
  final List<OfficeFurniture> floorDecals;
  final List<_WallChunk> wallChunks;
  final List<_Scene3DNode> sortedScene3d;

  static _FloorGeometryCache build(OfficeLayout layout) {
    const t = OfficeFloorPainter._outerWallThick;
    final f = OfficeFloorPlan.frame;
    final n = OfficeFloorPlan.notch;

    final innerL = <Offset>[
      Offset(f.left, f.top),
      Offset(f.right, f.top),
      Offset(f.right, n.top),
      Offset(n.left, n.top),
      Offset(n.left, f.bottom),
      Offset(f.left, f.bottom),
    ];

    final outerL = <Offset>[
      Offset(f.left - t, f.top - t),
      Offset(f.right + t, f.top - t),
      Offset(f.right + t, n.top + t),
      Offset(n.left + t, n.top + t),
      Offset(n.left + t, f.bottom + t),
      Offset(f.left - t, f.bottom + t),
    ];

    // 4 cạnh bệ hướng về người xem (mặt phải: x = right, x = notch.left; mặt trái: y = notch.top, y = bottom).
    final visibleEdges = <_PlinthEdge>[
      _PlinthEdge(
        Offset(f.right + t, f.top - t),
        Offset(f.right + t, n.top + t),
        isLeftFacing: false,
      ),
      _PlinthEdge(
        Offset(n.left + t, n.top + t),
        Offset(f.right + t, n.top + t),
        isLeftFacing: true,
      ),
      _PlinthEdge(
        Offset(n.left + t, n.top + t),
        Offset(n.left + t, f.bottom + t),
        isLeftFacing: false,
      ),
      _PlinthEdge(
        Offset(f.left - t, f.bottom + t),
        Offset(n.left + t, f.bottom + t),
        isLeftFacing: true,
      ),
    ];

    final verticalCorners = <Offset>[
      Offset(f.right + t, f.top - t),
      Offset(f.right + t, n.top + t),
      Offset(n.left + t, n.top + t),
      Offset(n.left + t, f.bottom + t),
      Offset(f.left - t, f.bottom + t),
    ];

    // Thu thập tọa độ giao cắt để tách đoạn tường tại các ngã ba/góc vuông.
    final areaById = <String, OfficeRoomDef>{
      for (final a in [...layout.rooms, ...layout.halls]) a.id: a,
    };

    // Xác định danh sách cửa phòng (bỏ khoảng nối mở giữa 2 hành lang).
    final roomDoors = <_RoomDoorInfo>[];
    final jambs = <_DoorJamb>[];
    for (final door in layout.doors) {
      final a = areaById[door.roomA];
      final b = areaById[door.roomB];
      if (a == null || b == null) continue;
      if (a.isHall && b.isHall) continue;
      final isHorizontal =
          (a.rect.bottom - b.rect.top).abs() < 1e-3 ||
          (a.rect.top - b.rect.bottom).abs() < 1e-3;
      final isGlass = a.glassWalls || b.glassWalls;
      roomDoors.add(
        _RoomDoorInfo(
          point: door.point,
          width: door.width,
          isHorizontal: isHorizontal,
          isGlass: isGlass,
        ),
      );
      final halfW = door.width / 2;
      final thick = isGlass
          ? OfficeFloorPainter._innerGlassThick + 0.02
          : OfficeFloorPainter._innerWallThick + 0.02;
      const postW = 0.085;
      final jambH = isGlass
          ? OfficeFloorPainter._innerGlassHeight - 0.04
          : OfficeFloorPainter._innerWallHeight - 0.06;
      for (final sign in const [-1.0, 1.0]) {
        if (isHorizontal) {
          final cx = door.point.dx + sign * (halfW - postW / 2);
          final cy = door.point.dy;
          jambs.add(
            _DoorJamb(
              boxRect: Rect.fromCenter(
                center: Offset(cx, cy),
                width: postW,
                height: thick,
              ),
              sortRect: Rect.fromLTRB(cx - postW / 2, cy, cx + postW / 2, cy),
              height: jambH,
              isGlass: isGlass,
            ),
          );
        } else {
          final cx = door.point.dx;
          final cy = door.point.dy + sign * (halfW - postW / 2);
          jambs.add(
            _DoorJamb(
              boxRect: Rect.fromCenter(
                center: Offset(cx, cy),
                width: thick,
                height: postW,
              ),
              sortRect: Rect.fromLTRB(cx, cy - postW / 2, cx, cy + postW / 2),
              height: jambH,
              isGlass: isGlass,
            ),
          );
        }
      }
    }

    // Tạo danh sách các đoạn tường đã tách nhỏ để sắp độ sâu chính xác cùng nội thất.
    final wallChunks = _buildWallChunks(layout.walls);

    // Tách decal sàn và nội thất 3D.
    final decals = <OfficeFurniture>[];
    final items3d = <OfficeFurniture>[];
    for (final item in layout.furniture) {
      if (item.kind.isFloorDecal) {
        decals.add(item);
      } else {
        items3d.add(item);
      }
    }

    // Dựng danh sách nút 3D và sắp xếp tô-pô ưu tiên theo depthOf.
    final nodes = <_Scene3DNode>[];
    var orderId = 0;
    for (final chunk in wallChunks) {
      nodes.add(
        _WallChunkNode(
          chunk: chunk,
          sortRect: chunk.sortRect,
          depth: chunk.sortRect.right + chunk.sortRect.bottom,
          orderId: orderId++,
        ),
      );
    }
    for (final jamb in jambs) {
      nodes.add(
        _DoorJambNode(
          jamb: jamb,
          sortRect: jamb.sortRect,
          depth: jamb.sortRect.right + jamb.sortRect.bottom,
          orderId: orderId++,
        ),
      );
    }
    for (final item in items3d) {
      final fp = item.footprint;
      nodes.add(
        _FurnitureNode(
          item: item,
          sortRect: fp,
          depth: fp.right + fp.bottom,
          orderId: orderId++,
        ),
      );
    }

    final sorted = _topologicalDepthSort(nodes);
    final labelAnchors = _computeRoomLabelAnchors(layout.rooms, items3d);

    return _FloorGeometryCache(
      wallCount: layout.walls.length,
      furnitureCount: layout.furniture.length,
      roomCount: layout.rooms.length,
      innerFloorPolygon: List.unmodifiable(innerL),
      outerPlinthPolygon: List.unmodifiable(outerL),
      plinthVisibleEdges: List.unmodifiable(visibleEdges),
      plinthVerticalCorners: List.unmodifiable(verticalCorners),
      roomDoors: List.unmodifiable(roomDoors),
      roomLabelAnchors: Map.unmodifiable(labelAnchors),
      floorDecals: List.unmodifiable(decals),
      wallChunks: List.unmodifiable(wallChunks),
      sortedScene3d: List.unmodifiable(sorted),
    );
  }

  /// Chọn vị trí mặt sàn thoáng nhất cho nhãn từng phòng (tránh bị đồ 3D và
  /// tường phía trước cao che khuất theo phép chiếu isometric).
  static Map<String, Offset> _computeRoomLabelAnchors(
    List<OfficeRoomDef> rooms,
    List<OfficeFurniture> items3d,
  ) {
    final f = OfficeFloorPlan.frame;
    final n = OfficeFloorPlan.notch;
    const eps = OfficeFloorPainter._eps;
    final result = <String, Offset>{};

    bool hasTallSouthWall(OfficeRoomDef room) {
      if (room.glassWalls) return false;
      final y = room.rect.bottom;
      if ((y - f.bottom).abs() < eps) return false;
      if ((y - n.top).abs() < eps && room.rect.left >= n.left - eps) {
        return false;
      }
      return true;
    }

    bool hasTallEastWall(OfficeRoomDef room) {
      if (room.glassWalls) return false;
      final x = room.rect.right;
      if ((x - f.right).abs() < eps) return false;
      if ((x - n.left).abs() < eps && room.rect.top >= n.top - eps) {
        return false;
      }
      return true;
    }

    for (final room in rooms) {
      final r = room.rect;
      final roomItems = [
        for (final item in items3d)
          if (r.contains(Offset(item.gx, item.gy))) item.footprint,
      ];
      final tallSouth = hasTallSouthWall(room);
      final tallEast = hasTallEastWall(room);
      final maxVisibleY = r.bottom - (tallSouth ? 1.65 : 0.68);
      final maxVisibleX = r.right - (tallEast ? 1.35 : 0.45);
      final minVisibleY = r.top + 0.55;
      final minVisibleX = r.left + 0.45;
      final labelHalfW = math.min(r.width * 0.34, 2.6);
      const labelHalfH = 0.38;

      final candidates = <(Offset pt, double bias)>[
        for (final fy in const [0.84, 0.22, 0.38, 0.54, 0.70, 0.14])
          for (final fx in const [0.50, 0.36, 0.64])
            (
              Offset(r.left + r.width * fx, r.top + r.height * fy),
              (fx - 0.5).abs() * 0.4 + (fy == 0.84 ? 0.0 : 0.12),
            ),
      ];

      Offset best = Offset(
        r.center.dx.clamp(minVisibleX, math.max(minVisibleX, maxVisibleX)),
        (r.bottom - 0.68).clamp(
          minVisibleY,
          math.max(minVisibleY, maxVisibleY),
        ),
      );
      var bestPenalty = double.infinity;
      for (final (pt, bias) in candidates) {
        final box = Rect.fromCenter(
          center: pt,
          width: labelHalfW * 2,
          height: labelHalfH * 2,
        );
        var penalty = bias;
        // Phạt nặng nếu nhãn rơi vào vùng bị tường phía trước/phải che khuất.
        if (pt.dy > maxVisibleY) {
          penalty += (pt.dy - maxVisibleY) * 8.0 + 3.0;
        }
        if (pt.dx > maxVisibleX) {
          penalty += (pt.dx - maxVisibleX) * 4.0 + 1.5;
        }
        if (pt.dy < minVisibleY) {
          penalty += (minVisibleY - pt.dy) * 4.0;
        }
        for (final fp in roomItems) {
          final inter = box.intersect(fp);
          if (inter.width > 0 && inter.height > 0) {
            penalty += inter.width * inter.height * 2.2;
          }
        }
        if (penalty < bestPenalty) {
          bestPenalty = penalty;
          best = pt;
        }
      }
      result[room.id] = best;
    }
    return result;
  }

  static List<_WallChunk> _buildWallChunks(List<OfficeWallSegment> walls) {
    final f = OfficeFloorPlan.frame;
    final n = OfficeFloorPlan.notch;
    const eps = OfficeFloorPainter._eps;

    bool isBackOuter(OfficeWallSegment s) {
      if (s.isHorizontal) return (s.a.dy - f.top).abs() < eps;
      return (s.a.dx - f.left).abs() < eps;
    }

    bool isFrontOuter(OfficeWallSegment s) {
      if (s.isHorizontal) {
        if ((s.a.dy - f.bottom).abs() < eps) return true;
        if ((s.a.dy - n.top).abs() < eps &&
            math.min(s.a.dx, s.b.dx) >= n.left - eps) {
          return true;
        }
        return false;
      }
      if ((s.a.dx - f.right).abs() < eps) return true;
      if ((s.a.dx - n.left).abs() < eps &&
          math.min(s.a.dy, s.b.dy) >= n.top - eps) {
        return true;
      }
      return false;
    }

    (double minCross, double maxCross) crossSpanOf(OfficeWallSegment s) {
      final back = isBackOuter(s);
      final front = isFrontOuter(s);
      final thick = (back || front)
          ? (s.kind == OfficeWallKind.glass
                ? OfficeFloorPainter._outerGlassThick
                : OfficeFloorPainter._outerWallThick)
          : (s.kind == OfficeWallKind.glass
                ? OfficeFloorPainter._innerGlassThick
                : OfficeFloorPainter._innerWallThick);
      final line = s.isHorizontal ? s.a.dy : s.a.dx;
      if (back) return (line - thick, line);
      if (front) return (line, line + thick);
      return (line - thick / 2, line + thick / 2);
    }

    // Gom các tọa độ cắt của tường vuông góc để tách tại ngã ba và khép góc đẹp.
    final horizontalWalls = [
      for (final w in walls)
        if (w.isHorizontal) w,
    ];
    final verticalWalls = [
      for (final w in walls)
        if (!w.isHorizontal) w,
    ];

    (double, double)? perpSpanAt(
      bool forHorizontal,
      double along,
      double line,
    ) {
      final others = forHorizontal ? verticalWalls : horizontalWalls;
      double? lo;
      double? hi;
      for (final other in others) {
        final otherLine = other.isHorizontal ? other.a.dy : other.a.dx;
        if ((otherLine - along).abs() > 0.02) continue;
        final oMin = other.isHorizontal
            ? math.min(other.a.dx, other.b.dx)
            : math.min(other.a.dy, other.b.dy);
        final oMax = other.isHorizontal
            ? math.max(other.a.dx, other.b.dx)
            : math.max(other.a.dy, other.b.dy);
        if (line < oMin - 0.02 || line > oMax + 0.02) continue;
        final span = crossSpanOf(other);
        lo = lo == null ? span.$1 : math.min(lo, span.$1);
        hi = hi == null ? span.$2 : math.max(hi, span.$2);
      }
      return lo == null ? null : (lo, hi!);
    }

    final chunks = <_WallChunk>[];
    for (final seg in walls) {
      final horizontal = seg.isHorizontal;
      final back = isBackOuter(seg);
      final front = isFrontOuter(seg);
      final line = horizontal ? seg.a.dy : seg.a.dx;
      final rawStart = horizontal
          ? math.min(seg.a.dx, seg.b.dx)
          : math.min(seg.a.dy, seg.b.dy);
      final rawEnd = horizontal
          ? math.max(seg.a.dx, seg.b.dx)
          : math.max(seg.a.dy, seg.b.dy);
      final (crossMin, crossMax) = crossSpanOf(seg);

      final height = back
          ? OfficeFloorPainter._backWallHeight
          : front
          ? OfficeFloorPainter._frontCutawayHeight
          : (seg.kind == OfficeWallKind.glass
                ? OfficeFloorPainter._innerGlassHeight
                : OfficeFloorPainter._innerWallHeight);

      // Tìm điểm chia: giữ nguyên đoạn cửa sổ, tách tường đặc/kính tại ngã ba và mỗi 2 ô.
      final cuts = <double>{rawStart, rawEnd};
      if (seg.kind != OfficeWallKind.window) {
        final others = horizontal ? verticalWalls : horizontalWalls;
        for (final other in others) {
          final oLine = other.isHorizontal ? other.a.dy : other.a.dx;
          if (oLine <= rawStart + 0.05 || oLine >= rawEnd - 0.05) continue;
          final oMin = other.isHorizontal
              ? math.min(other.a.dx, other.b.dx)
              : math.min(other.a.dy, other.b.dy);
          final oMax = other.isHorizontal
              ? math.max(other.a.dx, other.b.dx)
              : math.max(other.a.dy, other.b.dy);
          if (line >= oMin - 0.02 && line <= oMax + 0.02) {
            cuts.add(oLine);
          }
        }
        final baseCuts = cuts.toList()..sort();
        for (var i = 0; i + 1 < baseCuts.length; i++) {
          final a = baseCuts[i];
          final b = baseCuts[i + 1];
          final span = b - a;
          if (span > 2.2) {
            final steps = (span / 2.0).ceil();
            for (var s = 1; s < steps; s++) {
              cuts.add(a + span * (s / steps));
            }
          }
        }
      }

      final sortedCuts = cuts.toList()..sort();
      final startCap = perpSpanAt(horizontal, rawStart, line);
      final endCap = perpSpanAt(horizontal, rawEnd, line);

      for (var i = 0; i + 1 < sortedCuts.length; i++) {
        final c0 = sortedCuts[i];
        final c1 = sortedCuts[i + 1];
        if (c1 - c0 < eps) continue;
        final isFirst = i == 0;
        final isLast = i + 2 == sortedCuts.length;
        final visStart = isFirst && startCap != null
            ? math.min(c0, startCap.$1)
            : c0;
        final visEnd = isLast && endCap != null ? math.max(c1, endCap.$2) : c1;

        final boxRect = horizontal
            ? Rect.fromLTRB(visStart, crossMin, visEnd, crossMax)
            : Rect.fromLTRB(crossMin, visStart, crossMax, visEnd);
        final sortRect = horizontal
            ? Rect.fromLTRB(c0, line, c1, line)
            : Rect.fromLTRB(line, c0, line, c1);

        chunks.add(
          _WallChunk(
            kind: seg.kind,
            isHorizontal: horizontal,
            isExteriorFront: front,
            boxRect: boxRect,
            sortRect: sortRect,
            height: height,
            rawStart: c0,
            rawEnd: c1,
            joinStart: !isFirst,
            joinEnd: !isLast,
          ),
        );
      }
    }
    return chunks;
  }

  /// Sắp xếp tô-pô 2.5D cho tường, khung cửa và nội thất theo quan hệ che khuất
  /// isometric; dùng `depth` (`right + bottom`) làm khóa ưu tiên xác định.
  static List<_Scene3DNode> _topologicalDepthSort(List<_Scene3DNode> nodes) {
    final n = nodes.length;
    if (n <= 1) return nodes;

    final adj = List<List<int>>.generate(n, (_) => <int>[]);
    final inDegree = List<int>.filled(n, 0);
    final minU = List<double>.filled(n, 0);
    final maxU = List<double>.filled(n, 0);
    for (var i = 0; i < n; i++) {
      final r = nodes[i].sortRect;
      minU[i] = r.left - r.bottom - 0.35;
      maxU[i] = r.right - r.top + 0.35;
    }

    const eps = OfficeFloorPainter._eps;
    for (var i = 0; i < n; i++) {
      final ra = nodes[i].sortRect;
      final aMinU = minU[i];
      final aMaxU = maxU[i];
      for (var j = i + 1; j < n; j++) {
        if (aMaxU < minU[j] || maxU[j] < aMinU) continue;
        final rb = nodes[j].sortRect;
        final aLeft = ra.right <= rb.left + eps && ra.left < rb.right - eps;
        final bLeft = rb.right <= ra.left + eps && rb.left < ra.right - eps;
        final aAbove = ra.bottom <= rb.top + eps && ra.top < rb.bottom - eps;
        final bAbove = rb.bottom <= ra.top + eps && rb.top < ra.bottom - eps;

        final aBeforeB = (aLeft && !bAbove) || (aAbove && !bLeft);
        final bBeforeA = (bLeft && !aAbove) || (bAbove && !aLeft);
        if (aBeforeB && !bBeforeA) {
          adj[i].add(j);
          inDegree[j]++;
        } else if (bBeforeA && !aBeforeB) {
          adj[j].add(i);
          inDegree[i]++;
        }
      }
    }

    int compareNode(int a, int b) {
      final cmp = nodes[a].depth.compareTo(nodes[b].depth);
      if (cmp != 0) return cmp;
      return nodes[a].orderId.compareTo(nodes[b].orderId);
    }

    final emitted = List<bool>.filled(n, false);
    final ready = <int>[
      for (var i = 0; i < n; i++)
        if (inDegree[i] == 0) i,
    ];
    final result = <_Scene3DNode>[];

    while (result.length < n) {
      int pick;
      if (ready.isNotEmpty) {
        var bestIdx = 0;
        for (var k = 1; k < ready.length; k++) {
          if (compareNode(ready[k], ready[bestIdx]) < 0) bestIdx = k;
        }
        pick = ready.removeAt(bestIdx);
      } else {
        // Phá chu trình (nếu có do sai số biên) bằng nút có depth nhỏ nhất.
        pick = -1;
        for (var i = 0; i < n; i++) {
          if (emitted[i]) continue;
          if (pick < 0 || compareNode(i, pick) < 0) pick = i;
        }
      }
      emitted[pick] = true;
      result.add(nodes[pick]);
      for (final next in adj[pick]) {
        if (emitted[next]) continue;
        inDegree[next]--;
        if (inDegree[next] == 0) ready.add(next);
      }
    }

    return result;
  }
}

class _PlinthEdge {
  const _PlinthEdge(this.a, this.b, {required this.isLeftFacing});

  final Offset a;
  final Offset b;
  final bool isLeftFacing;
}

class _RoomDoorInfo {
  const _RoomDoorInfo({
    required this.point,
    required this.width,
    required this.isHorizontal,
    required this.isGlass,
  });

  final Offset point;
  final double width;
  final bool isHorizontal;
  final bool isGlass;
}

class _WallChunk {
  const _WallChunk({
    required this.kind,
    required this.isHorizontal,
    required this.isExteriorFront,
    required this.boxRect,
    required this.sortRect,
    required this.height,
    required this.rawStart,
    required this.rawEnd,
    required this.joinStart,
    required this.joinEnd,
  });

  final OfficeWallKind kind;
  final bool isHorizontal;
  final bool isExteriorFront;
  final Rect boxRect;
  final Rect sortRect;
  final double height;
  final double rawStart;
  final double rawEnd;
  final bool joinStart;
  final bool joinEnd;
}

class _DoorJamb {
  const _DoorJamb({
    required this.boxRect,
    required this.sortRect,
    required this.height,
    required this.isGlass,
  });

  final Rect boxRect;
  final Rect sortRect;
  final double height;
  final bool isGlass;
}

sealed class _Scene3DNode {
  const _Scene3DNode({
    required this.sortRect,
    required this.depth,
    required this.orderId,
  });

  final Rect sortRect;
  final double depth;
  final int orderId;
}

final class _WallChunkNode extends _Scene3DNode {
  const _WallChunkNode({
    required this.chunk,
    required super.sortRect,
    required super.depth,
    required super.orderId,
  });

  final _WallChunk chunk;
}

final class _DoorJambNode extends _Scene3DNode {
  const _DoorJambNode({
    required this.jamb,
    required super.sortRect,
    required super.depth,
    required super.orderId,
  });

  final _DoorJamb jamb;
}

final class _FurnitureNode extends _Scene3DNode {
  const _FurnitureNode({
    required this.item,
    required super.sortRect,
    required super.depth,
    required super.orderId,
  });

  final OfficeFurniture item;
}

class _PictureCacheKey {
  const _PictureCacheKey({
    required this.tileWidth,
    required this.origin,
    required this.scheme,
    required this.status,
    required this.isDark,
    required this.highContrast,
  });

  final double tileWidth;
  final Offset origin;
  final ColorScheme scheme;
  final AppStatusColors status;
  final bool isDark;
  final bool highContrast;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _PictureCacheKey &&
          other.tileWidth == tileWidth &&
          other.origin == origin &&
          other.scheme == scheme &&
          other.status == status &&
          other.isDark == isDark &&
          other.highContrast == highContrast;

  @override
  int get hashCode =>
      Object.hash(tileWidth, origin, scheme, status, isDark, highContrast);
}

class _CachedPictures {
  const _CachedPictures({required this.floorBase, required this.scene3d});

  final ui.Picture floorBase;
  final ui.Picture scene3d;

  void dispose() {
    floorBase.dispose();
    scene3d.dispose();
  }
}

enum _ColdBuildStage { geometry, floorBase, shadows, sceneBatch, done }

class _ColdBuildState {
  _ColdBuildState({
    required this.key,
    required this.generation,
    required this.layout,
    required this.origin,
    required this.scheme,
    required this.status,
    required this.isDark,
    required this.highContrast,
    _FloorGeometryCache? initialGeometry,
  }) : geometry = initialGeometry,
       stage = initialGeometry == null
           ? _ColdBuildStage.geometry
           : _ColdBuildStage.floorBase;

  final _PictureCacheKey key;
  final int generation;
  final OfficeLayout layout;
  final Offset origin;
  final ColorScheme scheme;
  final AppStatusColors status;
  final bool isDark;
  final bool highContrast;

  _FloorGeometryCache? geometry;
  _ColdBuildStage stage;
  int nextBatchIndex = 0;
  int totalBatches = 0;
  int completedSteps = 0;

  ui.Picture? floorBase;
  ui.Picture? shadows;
  final List<ui.Picture> completedBatches = <ui.Picture>[];

  OfficePalette? _palette;
  _ArchitecturalColors? _theme;
  OfficeIsoPrimitives? _iso;
  OfficeFurniturePainterKit? _kit;

  void _ensureKit() {
    if (_kit != null) return;
    Offset project(double gx, double gy, [double gz = 0]) =>
        origin + layout.projection.toScreen(gx, gy, gz);
    final palette = OfficePalette(
      scheme: scheme,
      status: status,
      isDark: isDark,
      highContrast: highContrast,
    );
    final theme = _ArchitecturalColors(
      scheme: scheme,
      status: status,
      palette: palette,
      isDark: isDark,
      highContrast: highContrast,
    );
    _palette = palette;
    _theme = theme;
    _iso = OfficeIsoPrimitives(project: project);
    _kit = OfficeFurniturePainterKit(project: project, palette: palette);
  }

  OfficePalette get palette {
    _ensureKit();
    return _palette!;
  }

  _ArchitecturalColors get theme {
    _ensureKit();
    return _theme!;
  }

  OfficeIsoPrimitives get iso {
    _ensureKit();
    return _iso!;
  }

  OfficeFurniturePainterKit get kit {
    _ensureKit();
    return _kit!;
  }

  void dispose() {
    floorBase?.dispose();
    floorBase = null;
    shadows?.dispose();
    shadows = null;
    for (final batch in completedBatches) {
      batch.dispose();
    }
    completedBatches.clear();
  }
}
