import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/features/screen/domain/screen_entities.dart';

typedef DecodedTile = ({int x, int y, ui.Image image});

/// Giữ lớp ảnh nền 1080p (`baseTiles` — 1 ảnh hoặc lưới 4×2 nén song song) cùng lưới các ô 128×128
/// đã thay đổi (`overlayTiles`) để vẽ trực tiếp lên GPU qua [TileCanvasPainter] (`< 0.3 ms/khung`).
///
/// Controller sống ở `_ScreenStreamViewState` nên bật/tắt Remote Control hay Phóng to/Thu nhỏ
/// không bao giờ bị đen màn hình; đồng thời đo FPS thực tế đã render qua [fpsNotifier].
class TileCanvasController extends ChangeNotifier {
  final List<DecodedTile> _baseTiles = [];
  final Map<int, DecodedTile> _overlayTiles = {};
  int _width = 0;
  int _height = 0;

  ScreenTileUpdate? _pendingFull;
  final Map<int, ScreenTile> _pendingTiles = {};
  bool _processing = false;
  bool _disposed = false;

  /// Đếm FPS thực tế theo cửa sổ trượt 1 giây (cập nhật ValueNotifier riêng để không rebuild canvas)
  final ValueNotifier<int> fpsNotifier = ValueNotifier<int>(0);
  final ListQueue<int> _frameTimestamps = ListQueue<int>();
  Timer? _fpsDecayTimer;

  /// Đã có ảnh sẵn sàng để vẽ hay chưa
  bool get hasImage => _baseTiles.isNotEmpty;
  List<DecodedTile> get baseTiles => _baseTiles;
  int get width => _width;
  int get height => _height;
  Iterable<DecodedTile> get tiles => _overlayTiles.values;

  /// Tiếp nhận một gói cập nhật từ `/api/screen/tiles` (FULL 1/8 ô hoặc các ô bẩn 128×128).
  void applyUpdate(ScreenTileUpdate update) {
    if (_disposed) return;
    if (update.isFull) {
      _pendingFull = update;
      _pendingTiles.clear();
    } else {
      for (final t in update.tiles) {
        _pendingTiles[(t.y << 16) | t.x] = t;
      }
    }
    if (!_processing) {
      unawaited(_drain());
    }
  }

  /// Xoá sạch ảnh hiện tại khi luồng màn hình dừng hẳn.
  void clear() {
    _pendingFull = null;
    _pendingTiles.clear();
    _fpsDecayTimer?.cancel();
    _fpsDecayTimer = null;
    _frameTimestamps.clear();
    if (!_disposed && fpsNotifier.value != 0) {
      fpsNotifier.value = 0;
    }
    final toDispose = <ui.Image>[
      for (final t in _baseTiles) t.image,
      for (final t in _overlayTiles.values) t.image,
    ];
    _baseTiles.clear();
    _overlayTiles.clear();
    _width = 0;
    _height = 0;
    if (!_disposed) {
      notifyListeners();
    }
    _disposeImagesAfterFrame(toDispose);
  }

  @override
  void dispose() {
    _disposed = true;
    _pendingFull = null;
    _pendingTiles.clear();
    _fpsDecayTimer?.cancel();
    _fpsDecayTimer = null;
    _frameTimestamps.clear();
    final toDispose = <ui.Image>[
      for (final t in _baseTiles) t.image,
      for (final t in _overlayTiles.values) t.image,
    ];
    _baseTiles.clear();
    _overlayTiles.clear();
    _disposeImagesAfterFrame(toDispose);
    fpsNotifier.dispose();
    super.dispose();
  }

  void _recordPaintedFrame() {
    if (_disposed) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    _frameTimestamps.addLast(now);
    _pruneAndPublishFps(now);
    _fpsDecayTimer ??= Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => _pruneAndPublishFps(DateTime.now().millisecondsSinceEpoch),
    );
  }

  void _pruneAndPublishFps(int nowMs) {
    if (_disposed) return;
    final cutoff = nowMs - 1000;
    while (_frameTimestamps.isNotEmpty && _frameTimestamps.first < cutoff) {
      _frameTimestamps.removeFirst();
    }
    final fps = _frameTimestamps.length;
    if (fpsNotifier.value != fps) {
      fpsNotifier.value = fps;
    }
    if (fps == 0) {
      _fpsDecayTimer?.cancel();
      _fpsDecayTimer = null;
    }
  }

  Future<ui.Image?> _decodeBytes(Uint8List bytes) async {
    ui.Codec? codec;
    try {
      codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      return frame.image;
    } catch (_) {
      return null;
    } finally {
      codec?.dispose();
    }
  }

  Future<void> _drain() async {
    _processing = true;
    try {
      while (!_disposed && (_pendingFull != null || _pendingTiles.isNotEmpty)) {
        final full = _pendingFull;
        if (full != null) {
          _pendingFull = null;
          if (full.tiles.isEmpty) continue;
          // Giải mã song song toàn bộ các ô nền (1 ô hoặc lưới 4×2 = 8 ô song song)
          final decoded = await Future.wait(
            full.tiles.map((t) async {
              final img = await _decodeBytes(t.jpeg);
              return img == null ? null : (x: t.x, y: t.y, image: img);
            }),
          );
          final nextBase = decoded.whereType<DecodedTile>().toList(
            growable: false,
          );
          if (nextBase.isEmpty) continue;
          if (_disposed) {
            for (final t in nextBase) {
              t.image.dispose();
            }
            return;
          }
          final toDispose = <ui.Image>[
            for (final t in _baseTiles) t.image,
            for (final t in _overlayTiles.values) t.image,
          ];
          _baseTiles
            ..clear()
            ..addAll(nextBase);
          _overlayTiles.clear();
          _width = full.width > 0 ? full.width : nextBase.first.image.width;
          _height = full.height > 0 ? full.height : nextBase.first.image.height;
          _recordPaintedFrame();
          notifyListeners();
          _disposeImagesAfterFrame(toDispose);
          continue;
        }

        if (_pendingTiles.isEmpty) break;
        final batch = _pendingTiles.values.toList(growable: false);
        _pendingTiles.clear();

        if (_baseTiles.isEmpty) {
          // Chưa có khung nền: bỏ qua delta mồ côi, đợi khung FULL
          continue;
        }

        // Giải mã song song chỉ các ô bẩn vừa thay đổi (~0.5–1.5 ms cho 1–6 ô 128×128)
        final decoded = await Future.wait(
          batch.map((t) async {
            final img = await _decodeBytes(t.jpeg);
            return img == null ? null : (x: t.x, y: t.y, image: img);
          }),
        );
        if (_disposed) {
          for (final d in decoded) {
            d?.image.dispose();
          }
          return;
        }

        final toDispose = <ui.Image>[];
        var changed = false;
        for (final item in decoded) {
          if (item == null) continue;
          final key = (item.y << 16) | item.x;
          final prev = _overlayTiles[key];
          if (prev != null) {
            toDispose.add(prev.image);
          }
          _overlayTiles[key] = item;
          changed = true;
        }
        if (changed) {
          _recordPaintedFrame();
          notifyListeners();
          _disposeImagesAfterFrame(toDispose);
        }
      }
    } finally {
      _processing = false;
    }
  }

  void _disposeImagesAfterFrame(List<ui.Image> images) {
    if (images.isEmpty) return;
    // Giải phóng texture sau khi khung hiện tại raster xong để không bao giờ lỗi vẽ ảnh đã dispose
    SchedulerBinding.instance.addPostFrameCallback((_) {
      for (final img in images) {
        img.dispose();
      }
    });
  }
}

/// Vẽ trực tiếp lớp ảnh nền 1080p (`baseTiles`) và đè các ô bẩn (`tiles`) lên framebuffer bằng GPU.
class TileCanvasPainter extends CustomPainter {
  TileCanvasPainter({required this.controller}) : super(repaint: controller);

  final TileCanvasController controller;

  @override
  void paint(Canvas canvas, Size size) {
    final base = controller.baseTiles;
    final fw = controller.width;
    final fh = controller.height;
    if (base.isEmpty || fw <= 0 || fh <= 0 || size.isEmpty) return;

    final paint = Paint()..filterQuality = FilterQuality.low;
    canvas.save();
    canvas.scale(size.width / fw, size.height / fh);
    for (final tile in base) {
      canvas.drawImage(
        tile.image,
        Offset(tile.x.toDouble(), tile.y.toDouble()),
        paint,
      );
    }
    for (final tile in controller.tiles) {
      canvas.drawImage(
        tile.image,
        Offset(tile.x.toDouble(), tile.y.toDouble()),
        paint,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant TileCanvasPainter oldDelegate) =>
      oldDelegate.controller != controller;
}
