import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

/// Mức độ phân giải khi nướng nền tĩnh của văn phòng thành ảnh bitmap.
enum OfficeBakeLevel {
  /// Độ phân giải thấp (0.5 px/đơn vị thế giới), phù hợp khi thu nhỏ toàn cảnh.
  low(0.5),

  /// Độ phân giải tiêu chuẩn (1.0 px/đơn vị thế giới), phù hợp khi xem bình thường.
  mid(1.0),

  /// Độ phân giải cao (2.0 px/đơn vị thế giới), phù hợp khi phóng cận cảnh.
  high(2.0);

  const OfficeBakeLevel(this.pixelScale);

  /// Hệ số điểm ảnh trên mỗi đơn vị toạ độ thế giới.
  final double pixelScale;
}

/// Ngưỡng làm tròn lên: bản nướng luôn có độ phân giải KHÔNG thấp hơn nhu cầu
/// (nhu cầu = tỷ lệ khung nhìn × devicePixelRatio), để nền không bị phóng to
/// rồi mờ so với nhân vật vẽ vector.
const double kOfficeBakeLowMidThreshold = 0.5;
const double kOfficeBakeMidHighThreshold = 1.0;

/// Cho phép phóng bản nướng tối đa 5% trước khi chuyển lên mức cao hơn.
const double kOfficeBakeUpscaleTolerance = 0.05;

/// Biên độ trễ khi hạ mức: chỉ hạ khi nhu cầu thấp hơn mức dưới 15%.
const double kOfficeBakeHysteresis = 0.15;

OfficeBakeLevel _roundUpLevel(double viewScale) {
  if (viewScale <= kOfficeBakeLowMidThreshold) return OfficeBakeLevel.low;
  if (viewScale <= kOfficeBakeMidHighThreshold) return OfficeBakeLevel.mid;
  return OfficeBakeLevel.high;
}

/// Chọn mức nướng bitmap theo tỷ lệ hiển thị [viewScale] (đã nhân DPR).
///
/// Khi [current] là `null`, chọn mức nhỏ nhất có `pixelScale >= viewScale`:
/// - `viewScale <= 0.5` => [OfficeBakeLevel.low]
/// - `0.5 < viewScale <= 1.0` => [OfficeBakeLevel.mid]
/// - `viewScale > 1.0` => [OfficeBakeLevel.high]
///
/// Khi đã có [current]: lên mức cao hơn khi `viewScale` vượt `pixelScale` của
/// mức hiện tại quá 5%; chỉ hạ mức khi `viewScale` thấp hơn `pixelScale` của
/// mức đích tới 15% (giữ mức cao hơn thì ảnh vẫn nét, chỉ tốn bộ nhớ).
OfficeBakeLevel bakeLevelForScale(
  double viewScale, {
  OfficeBakeLevel? current,
}) {
  if (!viewScale.isFinite) {
    return current ?? OfficeBakeLevel.mid;
  }
  if (viewScale <= 0) {
    return OfficeBakeLevel.low;
  }

  final target = _roundUpLevel(viewScale);
  if (current == null) return target;

  if (target.index > current.index) {
    return viewScale > current.pixelScale * (1.0 + kOfficeBakeUpscaleTolerance)
        ? target
        : current;
  }
  if (target.index < current.index) {
    for (var i = target.index; i < current.index; i++) {
      final candidate = OfficeBakeLevel.values[i];
      if (viewScale < candidate.pixelScale * (1.0 - kOfficeBakeHysteresis)) {
        return candidate;
      }
    }
  }
  return current;
}

/// Hàm chuyển đổi [ui.Picture] của một ô lưới thành [ui.Image].
typedef OfficeTileRasterizer = ui.Image Function(
  ui.Picture picture,
  int width,
  int height,
);

/// Mô tả hình học của một ô ảnh bitmap trong lưới nướng.
@immutable
class OfficeBakeTileSpec {
  const OfficeBakeTileSpec({
    required this.col,
    required this.row,
    required this.pixelWidth,
    required this.pixelHeight,
    required this.worldOrigin,
    required this.srcRect,
    required this.dstRect,
  });

  final int col;
  final int row;
  final int pixelWidth;
  final int pixelHeight;

  /// Góc trên-trái của ô trong hệ toạ độ thế giới.
  final Offset worldOrigin;

  /// Vùng nguồn trên ảnh ô tile (đơn vị điểm ảnh).
  final Rect srcRect;

  /// Vùng đích trên canvas thế giới (đơn vị toạ độ thế giới).
  final Rect dstRect;

  /// Dung lượng ước tính của ảnh RGBA8888 (4 byte mỗi điểm ảnh).
  int get byteSize => pixelWidth * pixelHeight * 4;
}

/// Mô tả toàn bộ lưới ô ảnh cho một [OfficeBakeLevel].
@immutable
class OfficeBakeGridSpec {
  const OfficeBakeGridSpec({
    required this.level,
    required this.cols,
    required this.rows,
    required this.totalPixelWidth,
    required this.totalPixelHeight,
    required this.tiles,
  });

  final OfficeBakeLevel level;
  final int cols;
  final int rows;
  final int totalPixelWidth;
  final int totalPixelHeight;
  final List<OfficeBakeTileSpec> tiles;

  /// Tổng số ô cho cả hai lớp nền (`floor` và `scene`).
  int get totalTileCount => tiles.length * 2;

  /// Tổng bộ nhớ RGBA8888 ước tính cho cả hai lớp ở mức này.
  int get totalBytes => totalPixelWidth * totalPixelHeight * 4 * 2;
}

/// Bộ nướng hai lớp vector tĩnh (`floor` và `scene`) của sơ đồ văn phòng thành
/// các ô ảnh [ui.Image] theo nhiều mức độ phân giải, nướng dần mỗi khung hình
/// một ô để không làm khựng giao diện.
///
/// Không sở hữu hai [ui.Picture] nguồn; [dispose] chỉ giải phóng các [ui.Image]
/// đã nướng. Mọi lỗi khi raster đều được bắt an toàn để chuyển sang trạng thái
/// [failed] và lùi về vẽ vector.
class OfficeWorldBake extends ChangeNotifier {
  OfficeWorldBake({
    required this.floor,
    required this.scene,
    required this.worldSize,
    this.maxTilePx = 1024,
    this.maxTotalBytes = 64 << 20,
    this.maxLevel = OfficeBakeLevel.high,
    OfficeTileRasterizer? rasterizer,
  }) : assert(maxTilePx > 0, 'maxTilePx phải lớn hơn 0'),
       assert(maxTotalBytes >= 0, 'maxTotalBytes không được âm'),
       _rasterizer = rasterizer ?? _defaultRasterize;

  final ui.Picture floor;
  final ui.Picture scene;
  final Size worldSize;
  final int maxTilePx;
  final int maxTotalBytes;
  final OfficeBakeLevel maxLevel;
  final OfficeTileRasterizer _rasterizer;

  final Map<OfficeBakeLevel, _BakedLevel> _readyLevels =
      <OfficeBakeLevel, _BakedLevel>{};
  final Queue<OfficeBakeLevel> _pendingLevels = Queue<OfficeBakeLevel>();
  _InProgressLevel? _inProgress;

  bool _scheduled = false;
  bool _failed = false;
  bool _disposed = false;
  int _bakedBytes = 0;

  /// Đã gặp lỗi khi nướng ảnh hay chưa (nếu `true`, luôn lùi về vector).
  bool get failed => _failed;

  /// Đã gọi [dispose] hay chưa.
  bool get isDisposed => _disposed;

  /// Tổng số byte RGBA8888 của mọi [ui.Image] hiện đang giữ trong bộ nhớ.
  int get bakedBytes => _bakedBytes;

  /// Tính lưới ô ảnh cho một kích thước thế giới và mức phóng bất kỳ.
  static OfficeBakeGridSpec computeGridSpec({
    required Size worldSize,
    required OfficeBakeLevel level,
    int maxTilePx = 1024,
  }) {
    assert(maxTilePx > 0, 'maxTilePx phải lớn hơn 0');
    if (worldSize.isEmpty ||
        !worldSize.width.isFinite ||
        !worldSize.height.isFinite) {
      return OfficeBakeGridSpec(
        level: level,
        cols: 0,
        rows: 0,
        totalPixelWidth: 0,
        totalPixelHeight: 0,
        tiles: const <OfficeBakeTileSpec>[],
      );
    }

    final scale = level.pixelScale;
    final totalPxW = math.max(1, (worldSize.width * scale).ceil());
    final totalPxH = math.max(1, (worldSize.height * scale).ceil());
    final cols = (totalPxW + maxTilePx - 1) ~/ maxTilePx;
    final rows = (totalPxH + maxTilePx - 1) ~/ maxTilePx;

    final tiles = <OfficeBakeTileSpec>[];
    for (var row = 0; row < rows; row++) {
      final pxTop = row * maxTilePx;
      final pxH = math.min(maxTilePx, totalPxH - pxTop);
      final worldTop = pxTop / scale;
      final worldBottom = math.min(worldSize.height, (pxTop + pxH) / scale);
      final srcH = (worldBottom - worldTop) * scale;

      for (var col = 0; col < cols; col++) {
        final pxLeft = col * maxTilePx;
        final pxW = math.min(maxTilePx, totalPxW - pxLeft);
        final worldLeft = pxLeft / scale;
        final worldRight = math.min(worldSize.width, (pxLeft + pxW) / scale);
        final srcW = (worldRight - worldLeft) * scale;

        tiles.add(
          OfficeBakeTileSpec(
            col: col,
            row: row,
            pixelWidth: pxW,
            pixelHeight: pxH,
            worldOrigin: Offset(worldLeft, worldTop),
            srcRect: Rect.fromLTWH(0, 0, srcW, srcH),
            dstRect: Rect.fromLTRB(
              worldLeft,
              worldTop,
              worldRight,
              worldBottom,
            ),
          ),
        );
      }
    }

    return OfficeBakeGridSpec(
      level: level,
      cols: cols,
      rows: rows,
      totalPixelWidth: totalPxW,
      totalPixelHeight: totalPxH,
      tiles: List<OfficeBakeTileSpec>.unmodifiable(tiles),
    );
  }

  /// Trả về thông số lưới ô ảnh của đối tượng này tại [level].
  OfficeBakeGridSpec gridSpecFor(OfficeBakeLevel level) =>
      computeGridSpec(worldSize: worldSize, level: level, maxTilePx: maxTilePx);

  /// Mức [level] đã nướng hoàn tất cả hai lớp `floor` và `scene` hay chưa.
  bool isReady(OfficeBakeLevel level) =>
      !_failed && !_disposed && _readyLevels.containsKey(level);

  /// Trả về mức cao nhất đã sẵn sàng không vượt quá [level], hoặc `null` nếu
  /// chưa có mức nào sẵn sàng (hoặc đã lỗi/đã huỷ).
  OfficeBakeLevel? bestReadyAtOrBelow(OfficeBakeLevel level) {
    if (_failed || _disposed) return null;
    for (var i = level.index; i >= 0; i--) {
      final candidate = OfficeBakeLevel.values[i];
      if (_readyLevels.containsKey(candidate)) {
        return candidate;
      }
    }
    return null;
  }

  /// Mức bản nướng dùng để vẽ khi cần độ phân giải [desired]: mức đã sẵn sàng
  /// nhỏ nhất có `pixelScale >= desired` (luôn nét). Trả `null` khi chưa có
  /// bản đủ nét mà mức [desired] vẫn nướng được: caller nên vẽ vector (nét) thay
  /// vì phóng to bản thấp hơn. Chỉ khi [desired] vượt [maxLevel] (Chế độ nhẹ)
  /// mới chấp nhận bản cao nhất hiện có dù bị phóng.
  OfficeBakeLevel? sharpestReadyFor(OfficeBakeLevel desired) {
    if (_failed || _disposed) return null;
    for (var i = desired.index; i < OfficeBakeLevel.values.length; i++) {
      final candidate = OfficeBakeLevel.values[i];
      if (_readyLevels.containsKey(candidate)) return candidate;
    }
    if (desired.index > maxLevel.index) {
      return bestReadyAtOrBelow(maxLevel);
    }
    return null;
  }

  /// Đưa [level] vào hàng đợi nướng dần từng ô nếu chưa có, không vượt
  /// [maxLevel] và còn nằm trong ngân sách [maxTotalBytes].
  void request(OfficeBakeLevel level) {
    if (_disposed || _failed) return;
    if (level.index > maxLevel.index) return;
    if (_readyLevels.containsKey(level)) return;
    if (_inProgress?.spec.level == level) return;
    if (_pendingLevels.contains(level)) return;

    final spec = gridSpecFor(level);
    if (spec.tiles.isEmpty) return;
    if (spec.totalBytes > maxTotalBytes) return;
    // Vượt ngân sách: nhường chỗ bằng cách giải phóng các mức đã nướng xa mức
    // đang cần nhất (mức đang cần chưa xong thì vẽ vector nên vẫn nét).
    if (!_makeRoomFor(spec.totalBytes, level)) return;

    _pendingLevels.addLast(level);
    _scheduleNextTile();
  }

  /// Vẽ lớp nền sàn đã nướng ở [level] vào toạ độ thế giới. Trả `false` nếu
  /// mức này chưa sẵn sàng hoặc đã lỗi để painter lùi về vector.
  bool paintFloor(Canvas canvas, OfficeBakeLevel level) =>
      _paintLayer(canvas, level, isScene: false);

  /// Vẽ lớp tường/nội thất 3D trong suốt đã nướng ở [level] vào toạ độ thế giới.
  /// Trả `false` nếu mức này chưa sẵn sàng hoặc đã lỗi để painter lùi về vector.
  bool paintScene(Canvas canvas, OfficeBakeLevel level) =>
      _paintLayer(canvas, level, isScene: true);

  bool _paintLayer(
    Canvas canvas,
    OfficeBakeLevel level, {
    required bool isScene,
  }) {
    if (_failed || _disposed) return false;
    final baked = _readyLevels[level];
    if (baked == null) return false;
    final tiles = isScene ? baked.sceneTiles : baked.floorTiles;
    final paint = Paint()
      ..filterQuality = FilterQuality.medium
      ..isAntiAlias = false;
    for (final tile in tiles) {
      canvas.drawImageRect(
        tile.image,
        tile.spec.srcRect,
        tile.spec.dstRect,
        paint,
      );
    }
    return true;
  }

  /// Giải phóng các mức đã nướng xong (xa [keep] nhất trước) cho tới khi còn đủ
  /// chỗ cho [needBytes]. Trả `false` nếu có giải phóng hết cũng không đủ.
  bool _makeRoomFor(int needBytes, OfficeBakeLevel keep) {
    while (_committedBytes() + needBytes > maxTotalBytes) {
      OfficeBakeLevel? victim;
      var farthest = -1;
      for (final level in _readyLevels.keys) {
        if (level == keep) continue;
        final distance = (level.index - keep.index).abs();
        if (distance > farthest) {
          farthest = distance;
          victim = level;
        }
      }
      if (victim == null) return false;
      final evicted = _readyLevels.remove(victim)!;
      _bakedBytes -= evicted.spec.totalBytes;
      if (_bakedBytes < 0) _bakedBytes = 0;
      evicted.dispose();
      notifyListeners();
    }
    return true;
  }

  int _committedBytes() {
    var total = 0;
    for (final baked in _readyLevels.values) {
      total += baked.spec.totalBytes;
    }
    final active = _inProgress;
    if (active != null) {
      total += active.spec.totalBytes;
    }
    for (final pending in _pendingLevels) {
      total += gridSpecFor(pending).totalBytes;
    }
    return total;
  }

  void _scheduleNextTile() {
    if (_disposed || _failed || _scheduled) return;
    _scheduled = true;
    final binding = SchedulerBinding.instance;
    final phase = binding.schedulerPhase;
    final needsFrame =
        phase == SchedulerPhase.idle ||
        phase == SchedulerPhase.postFrameCallbacks;
    final frameDone = binding.endOfFrame;
    if (needsFrame) {
      binding.scheduleFrame();
    }
    frameDone.then((_) {
      _scheduled = false;
      _bakeNextTile();
    });
  }

  void _bakeNextTile() {
    if (_disposed || _failed) return;

    var current = _inProgress;
    while (current == null && _pendingLevels.isNotEmpty) {
      final nextLevel = _pendingLevels.removeFirst();
      if (_readyLevels.containsKey(nextLevel)) continue;
      final spec = gridSpecFor(nextLevel);
      if (spec.tiles.isEmpty) continue;
      current = _InProgressLevel(spec: spec);
      _inProgress = current;
    }
    if (current == null) return;

    final tileCount = current.spec.tiles.length;
    final step = current.nextIndex;
    final isScene = step >= tileCount;
    final tileSpec = current.spec.tiles[isScene ? step - tileCount : step];
    final source = isScene ? scene : floor;

    final ui.Image image;
    try {
      image = _bakeSingleTile(source, tileSpec, current.spec.level.pixelScale);
    } catch (_) {
      _markFailed();
      return;
    }

    if (isScene) {
      current.sceneTiles.add(_BakedTile(spec: tileSpec, image: image));
    } else {
      current.floorTiles.add(_BakedTile(spec: tileSpec, image: image));
    }
    _bakedBytes += tileSpec.byteSize;
    current.nextIndex++;

    if (current.isComplete) {
      _readyLevels[current.spec.level] = _BakedLevel(
        spec: current.spec,
        floorTiles: List<_BakedTile>.unmodifiable(current.floorTiles),
        sceneTiles: List<_BakedTile>.unmodifiable(current.sceneTiles),
      );
      _inProgress = null;
      notifyListeners();
    }

    if (!_disposed &&
        !_failed &&
        (_inProgress != null || _pendingLevels.isNotEmpty)) {
      _scheduleNextTile();
    }
  }

  ui.Image _bakeSingleTile(
    ui.Picture source,
    OfficeBakeTileSpec tileSpec,
    double pixelScale,
  ) {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(
      recorder,
      Rect.fromLTWH(
        0,
        0,
        tileSpec.pixelWidth.toDouble(),
        tileSpec.pixelHeight.toDouble(),
      ),
    );
    canvas.scale(pixelScale, pixelScale);
    canvas.translate(-tileSpec.worldOrigin.dx, -tileSpec.worldOrigin.dy);
    canvas.drawPicture(source);
    final tilePicture = recorder.endRecording();
    try {
      return _rasterizer(
        tilePicture,
        tileSpec.pixelWidth,
        tileSpec.pixelHeight,
      );
    } finally {
      tilePicture.dispose();
    }
  }

  void _markFailed() {
    _failed = true;
    _pendingLevels.clear();
    _disposeAllImages();
    if (!_disposed) {
      notifyListeners();
    }
  }

  void _disposeAllImages() {
    for (final baked in _readyLevels.values) {
      baked.dispose();
    }
    _readyLevels.clear();
    _inProgress?.dispose();
    _inProgress = null;
    _bakedBytes = 0;
  }

  static ui.Image _defaultRasterize(
    ui.Picture picture,
    int width,
    int height,
  ) => picture.toImageSync(width, height);

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _pendingLevels.clear();
    _disposeAllImages();
    super.dispose();
  }
}

class _BakedTile {
  const _BakedTile({required this.spec, required this.image});

  final OfficeBakeTileSpec spec;
  final ui.Image image;
}

class _BakedLevel {
  const _BakedLevel({
    required this.spec,
    required this.floorTiles,
    required this.sceneTiles,
  });

  final OfficeBakeGridSpec spec;
  final List<_BakedTile> floorTiles;
  final List<_BakedTile> sceneTiles;

  void dispose() {
    for (final tile in floorTiles) {
      tile.image.dispose();
    }
    for (final tile in sceneTiles) {
      tile.image.dispose();
    }
  }
}

class _InProgressLevel {
  _InProgressLevel({required this.spec});

  final OfficeBakeGridSpec spec;
  final List<_BakedTile> floorTiles = <_BakedTile>[];
  final List<_BakedTile> sceneTiles = <_BakedTile>[];
  int nextIndex = 0;

  int get totalSteps => spec.tiles.length * 2;
  bool get isComplete => nextIndex >= totalSteps;

  void dispose() {
    for (final tile in floorTiles) {
      tile.image.dispose();
    }
    floorTiles.clear();
    for (final tile in sceneTiles) {
      tile.image.dispose();
    }
    sceneTiles.clear();
  }
}
