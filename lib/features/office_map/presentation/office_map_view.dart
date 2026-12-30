import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/perf/frame_governor.dart';
import 'package:muop_agent/core/perf/perf_runtime.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/liquid_glass.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/presentation/office_actor_layer.dart';
import 'package:muop_agent/features/office_map/presentation/office_floor_painter.dart';
import 'package:muop_agent/features/office_map/presentation/office_hud.dart';
import 'package:muop_agent/features/office_map/presentation/office_layout.dart';
import 'package:muop_agent/features/office_map/presentation/office_world_bake.dart';

/// Màn hình chế độ xem "Văn phòng" 2.5D isometric cho sơ đồ PM.
///
/// Chỉ nhận dữ liệu qua tham số [scene] đã xác nhận từ máy chủ; không gọi mạng,
/// không dùng `dart:io`, không polling và không cập nhật lạc quan.
class OfficeMapView extends StatefulWidget {
  const OfficeMapView({
    super.key,
    required this.scene,
    required this.onTaskTap,
    this.onShowGraph,
    this.onShowEvents,
    this.planStatusLabel = '',
    this.loading = false,
    this.error,
    this.clock,
    this.qualityOverride,
  });

  final OfficeScene scene;
  final void Function(String taskId) onTaskTap;
  final VoidCallback? onShowGraph;
  final VoidCallback? onShowEvents;
  final String planStatusLabel;
  final bool loading;
  final String? error;
  final DateTime Function()? clock;

  /// Nguồn chất lượng kết xuất tuỳ chọn cho kiểm thử để tiêm trực tiếp mà
  /// không chạm singleton [PerfRuntime]. Bỏ trống sẽ dùng [PerfRuntime.instance].
  final ValueListenable<PerfQuality>? qualityOverride;

  @override
  State<OfficeMapView> createState() => _OfficeMapViewState();
}

class _OfficeMapViewState extends State<OfficeMapView> {
  static const double _scenePadding = 76.0;
  static const int _cameraAnimDurationMs = 280;
  static const int _cameraAnimFps = 30;

  final OfficeLayout _layout = OfficeLayout();
  final TransformationController _transformController =
      TransformationController();
  final ThrottledTicker _cameraTicker = ThrottledTicker();
  final ValueNotifier<OfficeBakeLevel> _bakeLevel =
      ValueNotifier<OfficeBakeLevel>(OfficeBakeLevel.mid);

  OfficeWorldBake? _worldBake;
  _WorldBakeCacheKey? _worldBakeKey;
  _WorldBakeCacheKey? _pendingBakeKey;
  OfficeFloorPainter? _pendingBakeSource;
  bool _listeningColdBuild = false;
  _BakeThemeSnapshot? _bakeTheme;
  final List<OfficeWorldBake> _retiredBakes = <OfficeWorldBake>[];
  double _devicePixelRatio = 1.0;
  bool _isInteracting = false;

  late ValueListenable<PerfQuality> _qualitySource;
  late PerfQuality _quality;
  bool _retainedPerfRuntime = false;

  OfficeScene? _previousScene;
  OfficeZone? _focusedZone;
  String? _highlightedRoomId;
  Size? _lastViewport;
  bool _filterActiveOnly = false;
  bool _reduceMotion = false;
  bool _tickerOn = true;

  // Trạng thái nội suy camera khi phóng tới một phòng.
  _CameraTransition? _cameraTransition;

  Size get _worldSize => Size(
    _layout.screenBounds.width + _scenePadding * 2,
    _layout.screenBounds.height + _scenePadding * 2,
  );

  Offset get _origin => Offset(
    -_layout.screenBounds.left + _scenePadding,
    -_layout.screenBounds.top + _scenePadding,
  );

  Duration get _cameraTickInterval =>
      const Duration(microseconds: 1000000 ~/ _cameraAnimFps);

  OfficeBakeLevel get _maxBakeLevel {
    final index = _quality.maxBakeLevel.clamp(
      0,
      OfficeBakeLevel.values.length - 1,
    );
    return OfficeBakeLevel.values[index];
  }

  @override
  void initState() {
    super.initState();
    OfficeFloorPainter.attachColdBuildView();
    _attachQualitySource(initial: true);
    _cameraTicker.period = const Duration(milliseconds: _cameraAnimDurationMs);
    _cameraTicker.phase.addListener(_onCameraTick);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = reduceMotionOf(context);
    _tickerOn = tickerEnabledOf(context);
    _devicePixelRatio = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;
    if (_reduceMotion && _cameraTransition != null) {
      _finishCameraTransitionImmediately();
    }
    final scheme = context.scheme;
    final status = context.status;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    _bakeTheme = _BakeThemeSnapshot(
      scheme: scheme,
      status: status,
      isDark: isDark,
      highContrast: highContrast,
    );
    _clampBakeLevelToMax();
    _ensureWorldBake(
      scheme: scheme,
      status: status,
      isDark: isDark,
      highContrast: highContrast,
    );
    if (_lastViewport != null && !_isInteracting && _cameraTransition == null) {
      _updateBakeLevelFromTransform();
    }
  }

  @override
  void didUpdateWidget(covariant OfficeMapView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.scene != widget.scene) {
      _previousScene = oldWidget.scene;
    }
    if (oldWidget.qualityOverride != widget.qualityOverride) {
      _detachQualitySource();
      _attachQualitySource(initial: false);
      _syncBakeForQuality();
    }
  }

  @override
  void dispose() {
    OfficeFloorPainter.detachColdBuildView();
    _cancelPendingBake();
    _detachQualitySource();
    _cameraTicker.phase.removeListener(_onCameraTick);
    _cameraTicker.dispose();
    _disposeRetiredBakes();
    _worldBake?.dispose();
    _worldBake = null;
    _bakeLevel.dispose();
    _transformController.dispose();
    super.dispose();
  }

  void _attachQualitySource({required bool initial}) {
    final override = widget.qualityOverride;
    if (override != null) {
      _qualitySource = override;
    } else {
      PerfRuntime.instance.retain();
      _retainedPerfRuntime = true;
      _qualitySource = PerfRuntime.instance.qualityListenable;
    }
    _quality = _qualitySource.value;
    _qualitySource.addListener(_onQualityChanged);
    if (initial) {
      _clampBakeLevelToMax();
    }
  }

  void _detachQualitySource() {
    _qualitySource.removeListener(_onQualityChanged);
    if (_retainedPerfRuntime) {
      _retainedPerfRuntime = false;
      PerfRuntime.instance.release();
    }
  }

  void _onQualityChanged() {
    if (!mounted) return;
    final next = _qualitySource.value;
    if (next == _quality) return;
    _quality = next;
    _syncBakeForQuality();
    setState(() {});
  }

  void _clampBakeLevelToMax() {
    final maxLevel = _maxBakeLevel;
    if (_bakeLevel.value.index > maxLevel.index) {
      _bakeLevel.value = maxLevel;
    }
  }

  void _syncBakeForQuality() {
    _clampBakeLevelToMax();
    final theme = _bakeTheme;
    if (theme != null) {
      _ensureWorldBake(
        scheme: theme.scheme,
        status: theme.status,
        isDark: theme.isDark,
        highContrast: theme.highContrast,
      );
    }
    if (_lastViewport != null && !_isInteracting && _cameraTransition == null) {
      _updateBakeLevelFromTransform();
    }
  }

  double _effectiveScaleForMatrix(Matrix4 matrix) {
    final viewScale = matrix.getMaxScaleOnAxis();
    final dpr = _devicePixelRatio > 0 ? _devicePixelRatio : 1.0;
    return viewScale * dpr;
  }

  _WorldBakeCacheKey _buildBakeKey({
    required ColorScheme scheme,
    required AppStatusColors status,
    required bool isDark,
    required bool highContrast,
    required OfficeBakeLevel maxLevel,
  }) {
    return _WorldBakeCacheKey(
      layout: _layout,
      tileWidth: _layout.projection.tileWidth,
      origin: _origin,
      worldSize: _worldSize,
      scheme: scheme,
      statusSuccess: status.success,
      statusWarning: status.warning,
      isDark: isDark,
      highContrast: highContrast,
      maxLevel: maxLevel,
    );
  }

  _WorldBakeCacheKey? _currentBakeKey() {
    final theme = _bakeTheme;
    if (theme == null) return null;
    return _buildBakeKey(
      scheme: theme.scheme,
      status: theme.status,
      isDark: theme.isDark,
      highContrast: theme.highContrast,
      maxLevel: _maxBakeLevel,
    );
  }

  void _cancelPendingBake() {
    if (_listeningColdBuild) {
      OfficeFloorPainter.coldBuildProgress.removeListener(_onColdBuildProgress);
      _listeningColdBuild = false;
    }
    _pendingBakeKey = null;
    _pendingBakeSource = null;
  }

  void _onColdBuildProgress() {
    if (!mounted) {
      _cancelPendingBake();
      return;
    }
    final pendingKey = _pendingBakeKey;
    final pendingSource = _pendingBakeSource;
    if (pendingKey == null || pendingSource == null) {
      _cancelPendingBake();
      return;
    }
    final sources = pendingSource.bakeSourcesIfReady(pendingKey.worldSize);
    if (sources == null) return;

    _cancelPendingBake();
    if (!mounted || pendingKey != _currentBakeKey()) {
      return;
    }
    _createWorldBake(key: pendingKey, sources: sources);
    setState(() {});
  }

  void _createWorldBake({
    required _WorldBakeCacheKey key,
    required ({ui.Picture floor, ui.Picture scene, Size worldSize}) sources,
  }) {
    final oldBake = _worldBake;
    if (oldBake != null) {
      _retireBake(oldBake);
    }
    final created = OfficeWorldBake(
      floor: sources.floor,
      scene: sources.scene,
      worldSize: sources.worldSize,
      maxLevel: key.maxLevel,
    );
    _worldBake = created;
    _worldBakeKey = key;

    // Mặc định yêu cầu trước low và mid (nếu nằm trong maxLevel); high chỉ nướng khi cần.
    created.request(OfficeBakeLevel.low);
    if (key.maxLevel.index >= OfficeBakeLevel.mid.index) {
      created.request(OfficeBakeLevel.mid);
    }
    if (_bakeLevel.value == OfficeBakeLevel.high &&
        key.maxLevel.index >= OfficeBakeLevel.high.index) {
      created.request(OfficeBakeLevel.high);
    }
  }

  void _ensureWorldBake({
    required ColorScheme scheme,
    required AppStatusColors status,
    required bool isDark,
    required bool highContrast,
  }) {
    final nextKey = _buildBakeKey(
      scheme: scheme,
      status: status,
      isDark: isDark,
      highContrast: highContrast,
      maxLevel: _maxBakeLevel,
    );
    if (_worldBake != null && _worldBakeKey == nextKey) {
      _cancelPendingBake();
      return;
    }
    if (_worldBake == null && _pendingBakeKey == nextKey) {
      return;
    }

    _cancelPendingBake();
    final oldBake = _worldBake;
    if (oldBake != null) {
      _retireBake(oldBake);
      _worldBake = null;
      _worldBakeKey = null;
    }

    final sourcePainter = OfficeFloorPainter(
      layout: _layout,
      origin: _origin,
      scheme: scheme,
      status: status,
      isDark: isDark,
      highContrast: highContrast,
    );
    final sources = sourcePainter.bakeSourcesIfReady(_worldSize);
    if (sources != null) {
      _createWorldBake(key: nextKey, sources: sources);
      return;
    }

    _pendingBakeKey = nextKey;
    _pendingBakeSource = sourcePainter;
    if (!_listeningColdBuild) {
      OfficeFloorPainter.coldBuildProgress.addListener(_onColdBuildProgress);
      _listeningColdBuild = true;
    }
  }

  void _retireBake(OfficeWorldBake bake) {
    _retiredBakes.add(bake);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _disposeRetiredBakes();
    });
  }

  void _disposeRetiredBakes() {
    if (_retiredBakes.isEmpty) return;
    for (final bake in _retiredBakes) {
      bake.dispose();
    }
    _retiredBakes.clear();
  }

  void _updateBakeLevelFromTransform({bool useHysteresis = true}) {
    final maxLevel = _maxBakeLevel;
    final desired = bakeLevelForScale(
      _effectiveScaleForMatrix(_transformController.value),
      current: useHysteresis ? _bakeLevel.value : null,
    );
    final next = desired.index > maxLevel.index ? maxLevel : desired;
    if (next != _bakeLevel.value) {
      _bakeLevel.value = next;
    }
    // Đã có bản đủ nét (kể cả mức cao hơn, thu nhỏ vẫn nét) thì không nướng thêm,
    // tránh giải phóng một mức đang dùng chỉ để nướng mức thấp hơn.
    final bake = _worldBake;
    if (bake != null && bake.sharpestReadyFor(next) == null) {
      bake.request(next);
    }
  }

  void _handleInteractionStart(ScaleStartDetails details) {
    _isInteracting = true;
    _cancelCameraTransition();
  }

  void _handleInteractionUpdate(ScaleUpdateDetails details) {
    // Không đổi mức trong lúc đang kéo/phóng trừ khi mức hiện tại chưa sẵn sàng.
    final bake = _worldBake;
    if (bake != null && bake.isReady(_bakeLevel.value)) {
      return;
    }
    _updateBakeLevelFromTransform();
  }

  void _handleInteractionEnd(ScaleEndDetails details) {
    _isInteracting = false;
    _updateBakeLevelFromTransform();
  }

  Matrix4 _matrixFor(double scale, double tx, double ty) {
    final m = Matrix4.diagonal3Values(scale, scale, scale);
    m.setEntry(0, 3, tx);
    m.setEntry(1, 3, ty);
    return m;
  }

  Matrix4 _fitMatrix(Size viewport) {
    final scaleX = viewport.width / _worldSize.width;
    final scaleY = viewport.height / _worldSize.height;
    final fitScale = math.min(scaleX, scaleY).clamp(0.08, 1.35);
    final tx = (viewport.width - _worldSize.width * fitScale) / 2;
    final ty = (viewport.height - _worldSize.height * fitScale) / 2;
    return _matrixFor(fitScale, tx, ty);
  }

  Matrix4 _zoneFocusMatrix(Size viewport, OfficeZone zone) {
    final rect = _layout.zoneRect(zone);
    final corners = [
      _origin + _layout.projection.toScreen(rect.left, rect.top),
      _origin + _layout.projection.toScreen(rect.right, rect.top),
      _origin + _layout.projection.toScreen(rect.right, rect.bottom),
      _origin + _layout.projection.toScreen(rect.left, rect.bottom),
      _origin + _layout.pinAnchor(zone),
    ];
    final minX = corners.map((c) => c.dx).reduce(math.min);
    final maxX = corners.map((c) => c.dx).reduce(math.max);
    final minY = corners.map((c) => c.dy).reduce(math.min);
    final maxY = corners.map((c) => c.dy).reduce(math.max);
    final zoneW = math.max(120.0, maxX - minX + 96.0);
    final zoneH = math.max(100.0, maxY - minY + 112.0);
    final center = Offset((minX + maxX) / 2, (minY + maxY) / 2);

    final scale = math
        .min((viewport.width * 0.84) / zoneW, (viewport.height * 0.66) / zoneH)
        .clamp(0.36, 2.2);
    final tx = viewport.width / 2 - center.dx * scale;
    final ty = viewport.height / 2 - center.dy * scale;
    return _matrixFor(scale, tx, ty);
  }

  void _syncViewportFit(Size viewport) {
    if (viewport.isEmpty) return;
    final previous = _lastViewport;
    if (previous != null &&
        (previous.width - viewport.width).abs() < 0.5 &&
        (previous.height - viewport.height).abs() < 0.5) {
      return;
    }
    _lastViewport = viewport;
    _cancelCameraTransition();
    final target = _focusedZone != null
        ? _zoneFocusMatrix(viewport, _focusedZone!)
        : _fitMatrix(viewport);
    if (previous == null) {
      _transformController.value = target;
      _updateBakeLevelFromTransform(useHysteresis: false);
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _transformController.value = target;
        _updateBakeLevelFromTransform();
      });
    }
  }

  void _handleZoneTap(OfficeZone zone, {String? roomId}) {
    final viewport = _lastViewport;
    if (viewport == null || viewport.isEmpty) return;
    final nextZone = _focusedZone == zone ? null : zone;
    setState(() {
      _focusedZone = nextZone;
      _highlightedRoomId = nextZone != null ? roomId : null;
    });
    final target = nextZone != null
        ? _zoneFocusMatrix(viewport, nextZone)
        : _fitMatrix(viewport);
    _animateCameraTo(target);
  }

  void _animateCameraTo(Matrix4 target) {
    if (_reduceMotion || !_tickerOn) {
      _cancelCameraTransition();
      _transformController.value = target;
      _updateBakeLevelFromTransform();
      return;
    }
    final current = _transformController.value;
    _cameraTransition = _CameraTransition(
      fromScale: current.getMaxScaleOnAxis(),
      fromTx: current.entry(0, 3),
      fromTy: current.entry(1, 3),
      toScale: target.getMaxScaleOnAxis(),
      toTx: target.entry(0, 3),
      toTy: target.entry(1, 3),
      durationUs: _cameraAnimDurationMs * 1000,
    );
    _cameraTicker.start(interval: _cameraTickInterval);
  }

  void _onCameraTick() {
    final transition = _cameraTransition;
    if (transition == null) {
      _cameraTicker.stop();
      return;
    }
    transition.elapsedUs = math.min(
      transition.durationUs,
      transition.elapsedUs + _cameraTickInterval.inMicroseconds,
    );
    final rawT = (transition.elapsedUs / transition.durationUs).clamp(0.0, 1.0);
    final t = Curves.easeOutCubic.transform(rawT);
    final scale =
        transition.fromScale + (transition.toScale - transition.fromScale) * t;
    final tx = transition.fromTx + (transition.toTx - transition.fromTx) * t;
    final ty = transition.fromTy + (transition.toTy - transition.fromTy) * t;
    _transformController.value = _matrixFor(scale, tx, ty);
    if (transition.elapsedUs >= transition.durationUs) {
      _cancelCameraTransition();
      _updateBakeLevelFromTransform();
    }
  }

  void _finishCameraTransitionImmediately() {
    final transition = _cameraTransition;
    _cancelCameraTransition();
    if (transition != null) {
      _transformController.value = _matrixFor(
        transition.toScale,
        transition.toTx,
        transition.toTy,
      );
      _updateBakeLevelFromTransform();
    }
  }

  void _cancelCameraTransition() {
    _cameraTransition = null;
    _cameraTicker.stop();
  }

  void _handleFloorTapUp(TapUpDetails details) {
    final grid = _layout.projection.toGrid(details.localPosition - _origin);
    for (final room in _layout.rooms) {
      final rect = room.rect;
      if (grid.dx >= rect.left &&
          grid.dx <= rect.right &&
          grid.dy >= rect.top &&
          grid.dy <= rect.bottom) {
        if (room.zone != null) {
          _handleZoneTap(room.zone!, roomId: room.id);
        } else {
          setState(() {
            _focusedZone = null;
            _highlightedRoomId = _highlightedRoomId == room.id ? null : room.id;
          });
        }
        return;
      }
    }
  }

  OfficeScene _filteredScene(OfficeScene source) {
    if (!_filterActiveOnly) return source;
    final visible = source.actors
        .where((actor) {
          if (actor.rank == OfficeRank.manager) return true;
          return actor.activity != OfficeActivity.idle &&
              actor.activity != OfficeActivity.waiting &&
              actor.activity != OfficeActivity.done;
        })
        .toList(growable: false);
    return OfficeScene(
      actors: visible,
      lobbyQueueCount: source.lobbyQueueCount,
      doneCount: source.doneCount,
      overflowCount: source.overflowCount,
      runningCount: source.runningCount,
      totalCount: source.totalCount,
      planStatus: source.planStatus,
      locked: source.locked,
      pendingDecision: source.pendingDecision,
      loungeCount: source.loungeCount,
    );
  }

  bool get _isEmptyScene {
    final scene = widget.scene;
    final hasWorker = scene.actors.any((a) => a.rank != OfficeRank.manager);
    return !hasWorker &&
        scene.totalCount == 0 &&
        scene.lobbyQueueCount == 0 &&
        scene.doneCount == 0 &&
        scene.runningCount == 0;
  }

  String _resolvedPlanStatusLabel() {
    if (widget.planStatusLabel.trim().isNotEmpty) {
      return widget.planStatusLabel.trim();
    }
    return switch (widget.scene.planStatus.trim()) {
      'pending_approval' => 'Chờ duyệt kế hoạch',
      'executing' => 'Đang thực thi',
      'verifying' => 'Đang kiểm chứng',
      'completed' => 'Hoàn tất',
      'failed' => 'Thất bại',
      'rejected' => 'Đã từ chối',
      'cancelled' => 'Đã huỷ',
      '' => 'Chưa có kế hoạch',
      final raw => raw,
    };
  }

  /// Tên phòng vẽ chìm trên sàn (chỉ là nhãn, không bấm được). Hai phòng phụ
  /// kèm số đếm để người xem không mất thông tin hàng chờ và việc đã xong.
  Map<OfficeZone, String> _zoneLabels(OfficeScene scene) => {
    OfficeZone.managerRoom: 'Trưởng phòng',
    OfficeZone.meetingRoom: 'Phòng họp',
    OfficeZone.codingFloor: 'Khu lập trình',
    OfficeZone.qcRoom: 'Phòng QC',
    OfficeZone.docsRoom: scene.doneCount > 0
        ? 'Tài liệu · ${scene.doneCount} xong'
        : 'Tài liệu',
    OfficeZone.lobby: scene.lobbyQueueCount > 0
        ? 'Sảnh chờ · ${scene.lobbyQueueCount} chờ'
        : 'Sảnh chờ',
    OfficeZone.lounge: 'Phòng giải trí',
  };

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final duration = _reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 220);

    final errorText = widget.error?.trim() ?? '';
    final hasError = errorText.isNotEmpty;
    final displayScene = _filteredScene(widget.scene);
    final displayPrev = _previousScene != null
        ? _filteredScene(_previousScene!)
        : null;

    return Semantics(
      label: 'Sơ đồ văn phòng 2.5D',
      child: ColoredBox(
        color: scheme.surface,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final viewport = Size(constraints.maxWidth, constraints.maxHeight);
            _syncViewportFit(viewport);

            return Stack(
              fit: StackFit.expand,
              children: [
                // 1. Cảnh văn phòng 2.5D có thể phóng to / kéo di chuyển.
                InteractiveViewer(
                  key: const ValueKey('office-map-interactive-viewer'),
                  transformationController: _transformController,
                  constrained: false,
                  boundaryMargin: const EdgeInsets.all(240),
                  minScale: 0.08,
                  maxScale: 2.8,
                  onInteractionStart: _handleInteractionStart,
                  onInteractionUpdate: _handleInteractionUpdate,
                  onInteractionEnd: _handleInteractionEnd,
                  child: SizedBox(
                    width: _worldSize.width,
                    height: _worldSize.height,
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        // Sàn, tường cắt lớp và nội thất.
                        Positioned.fill(
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTapUp: _handleFloorTapUp,
                            child: RepaintBoundary(
                              child: CustomPaint(
                                key: const ValueKey('office-floor-paint'),
                                size: _worldSize,
                                painter: OfficeFloorPainter(
                                  layout: _layout,
                                  origin: _origin,
                                  scheme: scheme,
                                  status: status,
                                  isDark: isDark,
                                  highContrast: highContrast,
                                  highlightedZone: _focusedZone,
                                  highlightedRoomId: _highlightedRoomId,
                                  zoneLabels: _zoneLabels(widget.scene),
                                  labelFontFamily:
                                      DefaultTextStyle.of(context)
                                          .style
                                          .fontFamily ??
                                      Theme.of(context)
                                          .textTheme
                                          .bodyMedium
                                          ?.fontFamily,
                                  bake: _worldBake,
                                  bakeLevel: _bakeLevel,
                                ),
                              ),
                            ),
                          ),
                        ),
                        // Vùng chạm cho các bàn đang có công việc.
                        ..._buildDeskHitTargets(displayScene),
                        // Lớp nhân vật có sắp xếp độ sâu và di chuyển theo tuyến.
                        Positioned.fill(
                          child: OfficeActorLayer(
                            key: const ValueKey('office-actor-layer'),
                            layout: _layout,
                            origin: _origin,
                            scene: displayScene,
                            previousScene: displayPrev,
                            onTaskTap: widget.onTaskTap,
                            clock: widget.clock,
                            walkFps: _quality.walkFps,
                            spriteFps: _quality.spriteFps,
                            decorativeAnimations: _quality.decorativeAnimations,
                            showActorTags: _quality.showActorTags,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),

                // 2. Thẻ trạng thái rỗng / đang tải / lỗi (có chữ tiếng Việt).
                if (hasError || widget.loading || _isEmptyScene)
                  _buildStatusOverlay(
                    context: context,
                    scheme: scheme,
                    status: status,
                    isDark: isDark,
                    highContrast: highContrast,
                    duration: duration,
                    hasError: hasError,
                    errorText: errorText,
                  ),

                // 3. Banner giải thích khoá chat & badge overflow (trên hàng HUD dưới).
                Positioned(
                  left: 12,
                  right: 12,
                  bottom: 64,
                  child: SafeArea(
                    top: false,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _animatedReveal(
                          duration: duration,
                          child: widget.scene.overflowCount > 0
                              ? Padding(
                                  key: const ValueKey('office-overflow-badge'),
                                  padding: const EdgeInsets.only(bottom: 6),
                                  child: _buildOverflowBadge(
                                    context: context,
                                    scheme: scheme,
                                    isDark: isDark,
                                    highContrast: highContrast,
                                    count: widget.scene.overflowCount,
                                  ),
                                )
                              : const SizedBox.shrink(
                                  key: ValueKey('office-overflow-none'),
                                ),
                        ),
                        _animatedReveal(
                          duration: duration,
                          child: widget.scene.locked
                              ? _buildLockedBanner(
                                  context: context,
                                  scheme: scheme,
                                  status: status,
                                  isDark: isDark,
                                  highContrast: highContrast,
                                )
                              : const SizedBox.shrink(
                                  key: ValueKey('office-locked-none'),
                                ),
                        ),
                      ],
                    ),
                  ),
                ),

                // 4. Lớp phủ HUD 4 góc.
                OfficeHud(
                  key: _reduceMotion
                      ? ValueKey(
                          'office-hud-${widget.loading}-${widget.scene.locked}',
                        )
                      : null,
                  done: widget.scene.doneCount,
                  total: widget.scene.totalCount,
                  running: widget.scene.runningCount,
                  planStatusLabel: _resolvedPlanStatusLabel(),
                  locked: widget.scene.locked,
                  busy: widget.loading,
                  busyLabel: 'Đang tải…',
                  filterActive: _filterActiveOnly,
                  onShowGraph: widget.onShowGraph,
                  onShowEvents: widget.onShowEvents,
                  onFilter: () {
                    setState(() {
                      _filterActiveOnly = !_filterActiveOnly;
                    });
                  },
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _animatedReveal({required Duration duration, required Widget child}) {
    if (duration == Duration.zero) return child;
    return AnimatedSize(
      duration: duration,
      curve: Curves.easeOutCubic,
      child: AnimatedSwitcher(duration: duration, child: child),
    );
  }

  List<Widget> _buildDeskHitTargets(OfficeScene scene) {
    final targets = <Widget>[];
    for (final actor in scene.actors) {
      if (actor.rank == OfficeRank.assistant ||
          actor.rank == OfficeRank.manager ||
          actor.zone == OfficeZone.lounge ||
          actor.taskId.isEmpty ||
          actor.deskSlot == null) {
        continue;
      }
      final homeZone = homeZoneOfActor(actor);
      var deskGrid = safeOfficeAnchor(_layout, homeZone, slot: actor.deskSlot);
      if (homeZone == OfficeZone.codingFloor &&
          actor.deskSlot != null &&
          actor.deskSlot! >= 0 &&
          actor.deskSlot! < _layout.deskSlots.length) {
        final slotInfo = _layout.deskSlots[actor.deskSlot!];
        deskGrid = Offset(
          slotInfo.gridPoint.dx,
          slotInfo.gridPoint.dy +
              (slotInfo.facing == DeskFacing.negativeY ? -0.34 : 0.34),
        );
      }
      final screen =
          _origin + _layout.projection.toScreen(deskGrid.dx, deskGrid.dy);
      targets.add(
        Positioned(
          left: screen.dx - 24,
          top: screen.dy - 16,
          width: 48,
          height: 32,
          child: Semantics(
            button: true,
            label: 'Bàn làm việc, ${actor.title}',
            child: ExcludeSemantics(
              child: GestureDetector(
                key: ValueKey('office-desk-${actor.taskId}'),
                behavior: HitTestBehavior.opaque,
                onTap: () => widget.onTaskTap(actor.taskId),
              ),
            ),
          ),
        ),
      );
    }
    return targets;
  }

  Widget _buildStatusOverlay({
    required BuildContext context,
    required ColorScheme scheme,
    required AppStatusColors status,
    required bool isDark,
    required bool highContrast,
    required Duration duration,
    required bool hasError,
    required String errorText,
  }) {
    final Widget card;
    if (hasError) {
      card = _buildGlassCard(
        key: const ValueKey('office-error-state'),
        scheme: scheme,
        isDark: isDark,
        highContrast: highContrast,
        borderColor: scheme.error.withValues(alpha: 0.85),
        tintColor: Color.alphaBlend(
          scheme.error.withValues(alpha: isDark ? 0.16 : 0.10),
          scheme.surfaceContainerHigh,
        ),
        child: Semantics(
          liveRegion: true,
          label: 'Lỗi tải sơ đồ văn phòng: $errorText',
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.error_outline_rounded, color: scheme.error, size: 18),
              const SizedBox(width: 8),
              Flexible(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Không thể tải sơ đồ văn phòng',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: scheme.onSurface,
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      errorText,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: scheme.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    } else if (widget.loading) {
      card = _buildGlassCard(
        key: const ValueKey('office-loading-state'),
        scheme: scheme,
        isDark: isDark,
        highContrast: highContrast,
        child: Semantics(
          liveRegion: true,
          label: 'Đang tải sơ đồ văn phòng',
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              ThrottledSpinner(size: 16, strokeWidth: 2, color: scheme.primary),
              const SizedBox(width: 10),
              Flexible(
                child: Text(
                  'Đang tải sơ đồ văn phòng…',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: scheme.onSurface,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    } else {
      card = _buildGlassCard(
        key: const ValueKey('office-empty-state'),
        scheme: scheme,
        isDark: isDark,
        highContrast: highContrast,
        child: Semantics(
          label: 'Chưa có công việc nào trong văn phòng',
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.apartment_outlined,
                color: scheme.onSurfaceVariant,
                size: 22,
              ),
              const SizedBox(height: 6),
              Text(
                'Chưa có công việc nào trong văn phòng',
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: scheme.onSurface,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                'Khi kế hoạch bắt đầu, nhân sự sẽ vào nhận việc tại đây.',
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: scheme.onSurfaceVariant,
                  fontSize: 11.5,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return IgnorePointer(
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 72),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 320),
            child: AnimatedSwitcher(duration: duration, child: card),
          ),
        ),
      ),
    );
  }

  Widget _buildOverflowBadge({
    required BuildContext context,
    required ColorScheme scheme,
    required bool isDark,
    required bool highContrast,
    required int count,
  }) {
    return Semantics(
      label: 'Còn $count công việc khác vượt quá số bàn hiển thị',
      child: ExcludeSemantics(
        child: _buildGlassCard(
          scheme: scheme,
          isDark: isDark,
          highContrast: highContrast,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.more_horiz_rounded, size: 15, color: scheme.primary),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  '+$count việc khác',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: scheme.onSurface,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildLockedBanner({
    required BuildContext context,
    required ColorScheme scheme,
    required AppStatusColors status,
    required bool isDark,
    required bool highContrast,
  }) {
    return Semantics(
      key: const ValueKey('office-locked-banner'),
      label: 'Chat đang khoá vì kế hoạch đang chạy',
      child: ExcludeSemantics(
        child: _buildGlassCard(
          scheme: scheme,
          isDark: isDark,
          highContrast: highContrast,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          tintColor: Color.alphaBlend(
            status.warning.withValues(alpha: isDark ? 0.20 : 0.14),
            scheme.surfaceContainerHigh,
          ),
          borderColor: status.warning.withValues(alpha: 0.80),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.lock_outline_rounded, size: 14, color: status.warning),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  'Chat đang khoá vì kế hoạch đang chạy',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: scheme.onSurface,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildGlassCard({
    Key? key,
    required ColorScheme scheme,
    required bool isDark,
    required bool highContrast,
    required Widget child,
    EdgeInsetsGeometry padding = const EdgeInsets.symmetric(
      horizontal: 14,
      vertical: 11,
    ),
    Color? tintColor,
    Color? borderColor,
  }) {
    final fill = (tintColor ?? scheme.surfaceContainerHigh).withValues(
      alpha: highContrast ? 1.0 : kGlassTintOpacity,
    );
    final border =
        borderColor ??
        (highContrast
            ? scheme.outline
            : scheme.outlineVariant.withValues(alpha: isDark ? 0.88 : 0.76));

    return LiquidGlassContainer(
      key: key,
      borderRadius: BorderRadius.circular(14),
      fillColor: fill,
      borderColor: border,
      borderWidth: highContrast ? 1.4 : 1.0,
      padding: padding,
      boxShadow: [
        BoxShadow(
          color: scheme.shadow.withValues(alpha: isDark ? 0.30 : 0.12),
          blurRadius: 12,
          offset: const Offset(0, 4),
        ),
      ],
      child: child,
    );
  }
}

class _BakeThemeSnapshot {
  const _BakeThemeSnapshot({
    required this.scheme,
    required this.status,
    required this.isDark,
    required this.highContrast,
  });

  final ColorScheme scheme;
  final AppStatusColors status;
  final bool isDark;
  final bool highContrast;
}

class _WorldBakeCacheKey {
  const _WorldBakeCacheKey({
    required this.layout,
    required this.tileWidth,
    required this.origin,
    required this.worldSize,
    required this.scheme,
    required this.statusSuccess,
    required this.statusWarning,
    required this.isDark,
    required this.highContrast,
    required this.maxLevel,
  });

  final OfficeLayout layout;
  final double tileWidth;
  final Offset origin;
  final Size worldSize;
  final ColorScheme scheme;
  final Color statusSuccess;
  final Color statusWarning;
  final bool isDark;
  final bool highContrast;
  final OfficeBakeLevel maxLevel;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _WorldBakeCacheKey &&
          identical(other.layout, layout) &&
          other.tileWidth == tileWidth &&
          other.origin == origin &&
          other.worldSize == worldSize &&
          other.scheme == scheme &&
          other.statusSuccess == statusSuccess &&
          other.statusWarning == statusWarning &&
          other.isDark == isDark &&
          other.highContrast == highContrast &&
          other.maxLevel == maxLevel;

  @override
  int get hashCode => Object.hash(
    identityHashCode(layout),
    tileWidth,
    origin,
    worldSize,
    scheme,
    statusSuccess,
    statusWarning,
    isDark,
    highContrast,
    maxLevel,
  );
}

class _CameraTransition {
  _CameraTransition({
    required this.fromScale,
    required this.fromTx,
    required this.fromTy,
    required this.toScale,
    required this.toTx,
    required this.toTy,
    required this.durationUs,
  });

  final double fromScale;
  final double fromTx;
  final double fromTy;
  final double toScale;
  final double toTx;
  final double toTy;
  final int durationUs;
  int elapsedUs = 0;
}
