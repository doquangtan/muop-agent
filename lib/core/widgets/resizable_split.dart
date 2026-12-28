import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';

enum _DividerVisualState { idle, hovered, dragging }

/// Hai vùng ngang có thanh ở giữa kéo được để chỉnh tỉ lệ.
/// Nhấp đúp vào thanh để đưa về [defaultLeftFraction] (hoặc [initialLeftFraction] nếu không truyền).
/// Khi [showLeft] = false chỉ hiện vùng phải.
class ResizableSplitView extends StatefulWidget {
  const ResizableSplitView({
    super.key,
    required this.left,
    required this.right,
    this.showLeft = true,
    this.initialLeftFraction = 0.5,
    this.defaultLeftFraction,
    this.minLeftWidth = 280,
    this.minRightWidth = 420,
    this.dividerWidth = 10,
    this.onFractionChanged,
  });

  final Widget left;
  final Widget right;
  final bool showLeft;

  /// Tỉ lệ ban đầu (ví dụ giá trị đã lưu từ trước).
  final double initialLeftFraction;

  /// Tỉ lệ mặc định dùng khi người dùng nhấp đúp thanh chia.
  /// Nếu bỏ trống sẽ dùng [initialLeftFraction].
  final double? defaultLeftFraction;

  final double minLeftWidth;
  final double minRightWidth;

  /// Độ rộng vùng chạm của thanh chia (luôn tối thiểu 8px để dễ bắt).
  final double dividerWidth;

  /// Gọi một lần khi kết thúc thao tác kéo hoặc khi nhấp đúp về mặc định.
  final ValueChanged<double>? onFractionChanged;

  @override
  State<ResizableSplitView> createState() => _ResizableSplitViewState();
}

class _ResizableSplitViewState extends State<ResizableSplitView> {
  late final ValueNotifier<double> _fractionNotifier = ValueNotifier<double>(
    widget.initialLeftFraction,
  );
  final ValueNotifier<_DividerVisualState> _dividerState =
      ValueNotifier<_DividerVisualState>(_DividerVisualState.idle);

  bool _isHovered = false;
  bool _isDragging = false;
  bool _didDragMove = false;
  double _lastAvailable = 0;
  double _lastLo = 0;
  double _lastHi = 1;

  double get _effectiveDefaultFraction =>
      widget.defaultLeftFraction ?? widget.initialLeftFraction;

  @override
  void didUpdateWidget(covariant ResizableSplitView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialLeftFraction != oldWidget.initialLeftFraction &&
        !_isDragging) {
      _fractionNotifier.value = widget.initialLeftFraction;
    }
  }

  @override
  void dispose() {
    _fractionNotifier.dispose();
    _dividerState.dispose();
    super.dispose();
  }

  ({double lo, double hi}) _computeBounds(double available) {
    if (available <= 0) return (lo: 0.0, hi: 1.0);
    final minSum = widget.minLeftWidth + widget.minRightWidth;
    if (available <= minSum) {
      final ratio = minSum <= 0
          ? 0.5
          : (widget.minLeftWidth / minSum).clamp(0.0, 1.0).toDouble();
      return (lo: ratio, hi: ratio);
    }
    final lo = (widget.minLeftWidth / available).clamp(0.0, 1.0).toDouble();
    final hi = ((available - widget.minRightWidth) / available)
        .clamp(lo, 1.0)
        .toDouble();
    return (lo: lo, hi: hi);
  }

  void _syncDividerVisual() {
    _dividerState.value = _isDragging
        ? _DividerVisualState.dragging
        : (_isHovered
              ? _DividerVisualState.hovered
              : _DividerVisualState.idle);
  }

  void _handleDragStart(DragStartDetails details) {
    _isDragging = true;
    _didDragMove = false;
    _fractionNotifier.value = _fractionNotifier.value
        .clamp(_lastLo, _lastHi)
        .toDouble();
    _syncDividerVisual();
  }

  void _handleDragUpdate(DragUpdateDetails details) {
    if (_lastAvailable <= 0) return;
    if (details.delta.dx != 0) _didDragMove = true;
    final current = _fractionNotifier.value.clamp(_lastLo, _lastHi).toDouble();
    final next = (current * _lastAvailable + details.delta.dx) / _lastAvailable;
    _fractionNotifier.value = next.clamp(_lastLo, _lastHi).toDouble();
  }

  void _finishDrag() {
    final shouldNotify = _isDragging && _didDragMove;
    _isDragging = false;
    _didDragMove = false;
    _syncDividerVisual();
    if (shouldNotify) {
      final clamped = _fractionNotifier.value
          .clamp(_lastLo, _lastHi)
          .toDouble();
      _fractionNotifier.value = clamped;
      widget.onFractionChanged?.call(clamped);
    }
  }

  void _handleDoubleTap() {
    final clamped = _effectiveDefaultFraction
        .clamp(_lastLo, _lastHi)
        .toDouble();
    _fractionNotifier.value = clamped;
    widget.onFractionChanged?.call(clamped);
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.showLeft) return widget.right;

    final effectiveDividerWidth = math.max(8.0, widget.dividerWidth);
    final leftChild = RepaintBoundary(child: widget.left);
    final rightChild = RepaintBoundary(child: widget.right);
    final divider = MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      onEnter: (_) {
        _isHovered = true;
        _syncDividerVisual();
      },
      onExit: (_) {
        _isHovered = false;
        _syncDividerVisual();
      },
      child: GestureDetector(
        key: const Key('resizable-split-divider'),
        behavior: HitTestBehavior.opaque,
        onDoubleTap: _handleDoubleTap,
        onHorizontalDragStart: _handleDragStart,
        onHorizontalDragUpdate: _handleDragUpdate,
        onHorizontalDragEnd: (_) => _finishDrag(),
        onHorizontalDragCancel: _finishDrag,
        child: SizedBox(
          width: effectiveDividerWidth,
          child: ValueListenableBuilder<_DividerVisualState>(
            valueListenable: _dividerState,
            builder: (context, visualState, _) {
              final scheme = context.scheme;
              final highContrast = MediaQuery.highContrastOf(context);
              final duration = reduceMotionOf(context)
                  ? Duration.zero
                  : const Duration(milliseconds: 120);
              final (double lineWidth, Color lineColor) = switch (visualState) {
                _DividerVisualState.idle => (
                  1.0,
                  highContrast ? scheme.outline : scheme.outlineVariant,
                ),
                _DividerVisualState.hovered => (
                  2.5,
                  highContrast
                      ? scheme.primary
                      : scheme.primary.withValues(alpha: 0.65),
                ),
                _DividerVisualState.dragging => (3.0, scheme.primary),
              };
              return Center(
                child: AnimatedContainer(
                  duration: duration,
                  curve: Curves.easeOutCubic,
                  width: lineWidth,
                  height: double.infinity,
                  decoration: BoxDecoration(
                    color: lineColor,
                    borderRadius: BorderRadius.circular(lineWidth / 2),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final total = constraints.maxWidth;
        final available = math.max(0.0, total - effectiveDividerWidth);
        final bounds = _computeBounds(available);
        _lastAvailable = available;
        _lastLo = bounds.lo;
        _lastHi = bounds.hi;

        return ValueListenableBuilder<double>(
          valueListenable: _fractionNotifier,
          builder: (context, rawFraction, _) {
            final fraction = rawFraction.clamp(bounds.lo, bounds.hi).toDouble();
            final leftWidth = available * fraction;

            return Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(width: leftWidth, child: leftChild),
                divider,
                Expanded(child: rightChild),
              ],
            );
          },
        );
      },
    );
  }
}
