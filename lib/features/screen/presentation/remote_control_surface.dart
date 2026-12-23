import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/screen/domain/remote_key_map.dart';
import 'package:muop_agent/features/screen/domain/screen_entities.dart';
import 'package:muop_agent/features/screen/presentation/tile_canvas_controller.dart';

/// Khoảng tối thiểu giữa hai sự kiện di chuột (ms) để không làm nghẽn socket nhưng vẫn mượt (~40 Hz)
const _moveThrottleMs = 25;

/// Khoảng giữ tay để kích hoạt chuột phải trên màn hình cảm ứng
const _touchLongPressDuration = Duration(milliseconds: 450);

/// Ngưỡng dịch chuyển (px) để phân biệt chạm (click) với kéo (drag) trên cảm ứng
const _touchMoveSlop = 8.0;

/// Bề mặt hiển thị khung hình 1080p kèm bắt sự kiện chuột, cảm ứng và bàn phím từ xa.
///
/// Ảnh nền và các ô bẩn nằm trong [canvasController] (sống ở màn hình cha) và vẽ trực tiếp qua
/// [CustomPaint] + [TileCanvasPainter]; cây widget giữ cố định khi bật/tắt `controlActive` nên
/// không bao giờ bị đen màn hình hay mất khung khi bấm Remote Control hoặc Phóng to.
class RemoteControlSurface extends StatefulWidget {
  const RemoteControlSurface({
    super.key,
    required this.canvasController,
    required this.aspectRatio,
    required this.controlActive,
    required this.focusNode,
    required this.onInput,
    this.fill = false,
    this.showFpsBadge = true,
    this.touchPanZoomMode = false,
    this.rightClickNextTap = false,
    this.forwardHover = false,
    this.onConsumeRightClick,
    this.onFocusChanged,
  });

  final TileCanvasController canvasController;
  final double aspectRatio;
  final bool controlActive;
  final FocusNode focusNode;
  final void Function(RemoteInputEvent event) onInput;
  final bool fill;
  final bool showFpsBadge;
  final bool touchPanZoomMode;
  final bool rightClickNextTap;

  /// Gửi vị trí khi chỉ rê chuột (không bấm). Mặc định tắt: mỗi `Move` làm con trỏ THẬT của máy chủ
  /// nhảy theo, nên chỉ gửi khi có thao tác (bấm, kéo, cuộn).
  final bool forwardHover;
  final VoidCallback? onConsumeRightClick;
  final ValueChanged<bool>? onFocusChanged;

  @override
  State<RemoteControlSurface> createState() => _RemoteControlSurfaceState();
}

class _RemoteControlSurfaceState extends State<RemoteControlSurface> {
  final Map<int, RemoteMouseButton> _mouseButtons = {};
  final Map<int, Offset> _touchPositions = {};
  int? _primaryTouchId;
  Offset? _touchDownPos;
  bool _touchDragging = false;
  bool _touchLongPressFired = false;
  Timer? _longPressTimer;

  int _lastMoveMs = 0;

  /// Vị trí cuối đã gửi (chuẩn hoá), để cuộn chỉ đặt lại con trỏ khi cần
  (double, double)? _lastSent;
  bool _hasFocus = false;
  bool _hasImage = false;
  bool _ctrlDown = false;
  bool _altDown = false;
  bool _metaDown = false;

  @override
  void initState() {
    super.initState();
    _hasImage = widget.canvasController.hasImage;
    widget.canvasController.addListener(_onCanvasPresenceChanged);
  }

  @override
  void didUpdateWidget(covariant RemoteControlSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.canvasController != widget.canvasController) {
      oldWidget.canvasController.removeListener(_onCanvasPresenceChanged);
      widget.canvasController.addListener(_onCanvasPresenceChanged);
      _hasImage = widget.canvasController.hasImage;
    }
    if (oldWidget.controlActive && !widget.controlActive) {
      _cancelTouchState();
      _mouseButtons.clear();
      _ctrlDown = false;
      _altDown = false;
      _metaDown = false;
    }
  }

  void _onCanvasPresenceChanged() {
    final nowHas = widget.canvasController.hasImage;
    if (nowHas != _hasImage && mounted) {
      setState(() => _hasImage = nowHas);
    }
  }

  @override
  void dispose() {
    widget.canvasController.removeListener(_onCanvasPresenceChanged);
    _cancelTouchState();
    super.dispose();
  }

  void _cancelTouchState() {
    _longPressTimer?.cancel();
    _longPressTimer = null;
    _touchPositions.clear();
    _primaryTouchId = null;
    _touchDownPos = null;
    _touchDragging = false;
    _touchLongPressFired = false;
  }

  (double, double) _normalize(Offset local, Size size) {
    if (size.width <= 0 || size.height <= 0) return (0.0, 0.0);
    return (
      (local.dx / size.width).clamp(0.0, 1.0),
      (local.dy / size.height).clamp(0.0, 1.0),
    );
  }

  void _sendMoveThrottled(double nx, double ny, {bool force = false}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!force && now - _lastMoveMs < _moveThrottleMs) return;
    _lastMoveMs = now;
    _lastSent = (nx, ny);
    widget.onInput(RemoteInputEvent.move(nx, ny));
  }

  /// Cuộn không mang toạ độ: đặt con trỏ máy chủ vào đúng chỗ trước, chỉ khi vị trí khác lần gửi gần nhất
  void _ensurePointerAt(double nx, double ny) {
    final last = _lastSent;
    if (last != null &&
        (last.$1 - nx).abs() < 0.002 &&
        (last.$2 - ny).abs() < 0.002) {
      return;
    }
    _sendMoveThrottled(nx, ny, force: true);
  }

  RemoteMouseButton _buttonFromMask(int buttons) {
    if ((buttons & kSecondaryMouseButton) != 0) return RemoteMouseButton.right;
    if ((buttons & kMiddleMouseButton) != 0) return RemoteMouseButton.middle;
    return RemoteMouseButton.left;
  }

  void _onPointerDown(PointerDownEvent event, Size size) {
    if (!widget.controlActive) return;
    if (event.kind == PointerDeviceKind.touch) {
      if (widget.touchPanZoomMode) return;
      _handleTouchDown(event, size);
      return;
    }
    if (!widget.focusNode.hasFocus) {
      widget.focusNode.requestFocus();
    }
    final (nx, ny) = _normalize(event.localPosition, size);
    final btn = _buttonFromMask(event.buttons);
    _mouseButtons[event.pointer] = btn;
    _lastMoveMs = DateTime.now().millisecondsSinceEpoch;
    _lastSent = (nx, ny);
    widget.onInput(RemoteInputEvent.mouseDown(btn, x: nx, y: ny));
  }

  void _onPointerMove(PointerMoveEvent event, Size size) {
    if (!widget.controlActive) return;
    if (event.kind == PointerDeviceKind.touch) {
      if (widget.touchPanZoomMode) return;
      _handleTouchMove(event, size);
      return;
    }
    final (nx, ny) = _normalize(event.localPosition, size);
    _sendMoveThrottled(nx, ny);
  }

  void _onPointerUp(PointerUpEvent event, Size size) {
    if (!widget.controlActive) return;
    if (event.kind == PointerDeviceKind.touch) {
      if (widget.touchPanZoomMode) return;
      _handleTouchUp(event, size);
      return;
    }
    final (nx, ny) = _normalize(event.localPosition, size);
    final btn = _mouseButtons.remove(event.pointer) ?? RemoteMouseButton.left;
    widget.onInput(RemoteInputEvent.mouseUp(btn, x: nx, y: ny));
  }

  void _onPointerCancel(PointerCancelEvent event, Size size) {
    if (!widget.controlActive) return;
    if (event.kind == PointerDeviceKind.touch) {
      if (_touchDragging) {
        final (nx, ny) = _normalize(event.localPosition, size);
        widget.onInput(
          RemoteInputEvent.mouseUp(RemoteMouseButton.left, x: nx, y: ny),
        );
      }
      _cancelTouchState();
      return;
    }
    final btn = _mouseButtons.remove(event.pointer);
    if (btn != null) {
      widget.onInput(RemoteInputEvent.mouseUp(btn));
    }
  }

  void _onPointerHover(PointerHoverEvent event, Size size) {
    if (!widget.controlActive) return;
    if (event.kind == PointerDeviceKind.touch) return;
    if (!widget.forwardHover) return;
    final (nx, ny) = _normalize(event.localPosition, size);
    _sendMoveThrottled(nx, ny);
  }

  void _onPointerSignal(PointerSignalEvent event, Size size) {
    if (!widget.controlActive) return;
    if (event is PointerScrollEvent) {
      final dx = event.scrollDelta.dx / 40.0;
      final dy = event.scrollDelta.dy / 40.0;
      if (dx != 0 || dy != 0) {
        final (nx, ny) = _normalize(event.localPosition, size);
        _ensurePointerAt(nx, ny);
        widget.onInput(RemoteInputEvent.scroll(dx, dy));
      }
    }
  }

  void _handleTouchDown(PointerDownEvent event, Size size) {
    _touchPositions[event.pointer] = event.localPosition;
    if (_touchPositions.length == 1) {
      _primaryTouchId = event.pointer;
      _touchDownPos = event.localPosition;
      _touchDragging = false;
      _touchLongPressFired = false;
      _longPressTimer?.cancel();
      final (nx, ny) = _normalize(event.localPosition, size);
      _longPressTimer = Timer(_touchLongPressDuration, () {
        if (!mounted || !widget.controlActive) return;
        if (_touchPositions.length != 1 || _touchDragging) return;
        _touchLongPressFired = true;
        HapticFeedback.mediumImpact();
        widget.onInput(
          RemoteInputEvent.mouseDown(RemoteMouseButton.right, x: nx, y: ny),
        );
        widget.onInput(
          RemoteInputEvent.mouseUp(RemoteMouseButton.right, x: nx, y: ny),
        );
      });
    } else {
      _longPressTimer?.cancel();
      if (_touchDragging) {
        _touchDragging = false;
        widget.onInput(RemoteInputEvent.mouseUp(RemoteMouseButton.left));
      }
    }
  }

  void _handleTouchMove(PointerMoveEvent event, Size size) {
    final prev = _touchPositions[event.pointer];
    _touchPositions[event.pointer] = event.localPosition;
    if (_touchPositions.length >= 2) {
      if (prev != null) {
        final delta = event.localPosition - prev;
        final dx = -delta.dx / 24.0;
        final dy = -delta.dy / 24.0;
        if (dx.abs() >= 0.08 || dy.abs() >= 0.08) {
          final (nx, ny) = _normalize(event.localPosition, size);
          _ensurePointerAt(nx, ny);
          widget.onInput(RemoteInputEvent.scroll(dx, dy));
        }
      }
      return;
    }
    if (event.pointer != _primaryTouchId || _touchLongPressFired) return;
    final start = _touchDownPos;
    if (!_touchDragging && start != null) {
      if ((event.localPosition - start).distance >= _touchMoveSlop) {
        _longPressTimer?.cancel();
        _touchDragging = true;
        final (sx, sy) = _normalize(start, size);
        widget.onInput(
          RemoteInputEvent.mouseDown(RemoteMouseButton.left, x: sx, y: sy),
        );
      }
    }
    if (_touchDragging) {
      final (nx, ny) = _normalize(event.localPosition, size);
      _sendMoveThrottled(nx, ny);
    }
  }

  void _handleTouchUp(PointerUpEvent event, Size size) {
    _longPressTimer?.cancel();
    _touchPositions.remove(event.pointer);
    final (nx, ny) = _normalize(event.localPosition, size);
    if (event.pointer == _primaryTouchId) {
      if (_touchDragging) {
        widget.onInput(
          RemoteInputEvent.mouseUp(RemoteMouseButton.left, x: nx, y: ny),
        );
      } else if (!_touchLongPressFired) {
        final button = widget.rightClickNextTap
            ? RemoteMouseButton.right
            : RemoteMouseButton.left;
        if (widget.rightClickNextTap) {
          widget.onConsumeRightClick?.call();
        }
        widget.onInput(RemoteInputEvent.mouseDown(button, x: nx, y: ny));
        widget.onInput(RemoteInputEvent.mouseUp(button, x: nx, y: ny));
      }
      _primaryTouchId = null;
      _touchDownPos = null;
      _touchDragging = false;
      _touchLongPressFired = false;
    }
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (!widget.controlActive) return KeyEventResult.ignored;
    final keyName = remoteKeyName(event.physicalKey, event.logicalKey);
    if (keyName != null) {
      _trackModifier(keyName, event is! KeyUpEvent);
    }

    if (event is KeyDownEvent || event is KeyRepeatEvent) {
      final ch = event.character;
      final isUnicodeText =
          ch != null &&
          ch.isNotEmpty &&
          ch.codeUnitAt(0) > 0x7E &&
          !_ctrlDown &&
          !_altDown &&
          !_metaDown;
      if (isUnicodeText) {
        widget.onInput(RemoteInputEvent.text(ch));
        return KeyEventResult.handled;
      }
      if (keyName != null) {
        widget.onInput(RemoteInputEvent.keyDown(keyName, text: ch));
        return KeyEventResult.handled;
      }
      if (ch != null && ch.isNotEmpty) {
        widget.onInput(RemoteInputEvent.text(ch));
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (event is KeyUpEvent && keyName != null) {
      widget.onInput(RemoteInputEvent.keyUp(keyName));
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _trackModifier(String key, bool down) {
    if (key == 'ControlLeft' || key == 'ControlRight') _ctrlDown = down;
    if (key == 'AltLeft' || key == 'AltRight') _altDown = down;
    if (key == 'MetaLeft' || key == 'MetaRight') _metaDown = down;
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = reduceMotionOf(context);
    final safeAspect = widget.aspectRatio.isFinite && widget.aspectRatio > 0.1
        ? widget.aspectRatio
        : 16 / 9;

    final Widget content;
    if (!_hasImage) {
      content = Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const ThrottledSpinner(size: 36, strokeWidth: 2),
          const SizedBox(height: 12),
          Text(
            'Đang nhận khung hình đầu tiên…',
            style: textTheme.bodySmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      );
    } else {
      // `CustomPaint` luôn nằm cố định ở đáy Stack, tách khỏi lớp bắt chuột để bật/tắt Remote Control
      // không bao giờ làm unmount canvas hay đen màn hình.
      content = AspectRatio(
        aspectRatio: safeAspect,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final size = Size(constraints.maxWidth, constraints.maxHeight);
            return Stack(
              fit: StackFit.expand,
              children: [
                RepaintBoundary(
                  child: CustomPaint(
                    key: const Key('remote-tile-custom-paint'),
                    painter: TileCanvasPainter(
                      controller: widget.canvasController,
                    ),
                    size: Size.infinite,
                  ),
                ),
                if (widget.controlActive)
                  Positioned.fill(
                    child: MouseRegion(
                      cursor: SystemMouseCursors.precise,
                      child: Listener(
                        key: const Key('remote-control-pointer-surface'),
                        behavior: HitTestBehavior.opaque,
                        onPointerDown: (e) => _onPointerDown(e, size),
                        onPointerMove: (e) => _onPointerMove(e, size),
                        onPointerUp: (e) => _onPointerUp(e, size),
                        onPointerCancel: (e) => _onPointerCancel(e, size),
                        onPointerHover: (e) => _onPointerHover(e, size),
                        onPointerSignal: (e) => _onPointerSignal(e, size),
                        child: AnimatedContainer(
                          duration: reduceMotion
                              ? Duration.zero
                              : const Duration(milliseconds: 160),
                          decoration: BoxDecoration(
                            border: Border.all(
                              color: _hasFocus
                                  ? colorScheme.primary
                                  : colorScheme.primary.withAlpha(110),
                              width: _hasFocus ? 2 : 1.5,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                if (widget.showFpsBadge)
                  Positioned(
                    top: 8,
                    right: 8,
                    child: IgnorePointer(
                      child: ScreenFpsBadge(
                        controller: widget.canvasController,
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      );
    }

    final wrapped = Focus(
      focusNode: widget.focusNode,
      onFocusChange: (focused) {
        if (_hasFocus != focused) {
          setState(() => _hasFocus = focused);
          widget.onFocusChanged?.call(focused);
        }
      },
      onKeyEvent: _handleKeyEvent,
      child: ColoredBox(
        color: colorScheme.scrim,
        child: Center(child: content),
      ),
    );

    if (widget.fill) return wrapped;
    return AspectRatio(aspectRatio: safeAspect, child: wrapped);
  }
}

/// Nhãn hiển thị FPS thực tế ở góc trên bên phải khung màn hình (`IgnorePointer`, không cản click chuột).
class ScreenFpsBadge extends StatelessWidget {
  const ScreenFpsBadge({super.key, required this.controller});

  final TileCanvasController controller;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return ValueListenableBuilder<int>(
      valueListenable: controller.fpsNotifier,
      builder: (context, fps, _) {
        final idle = fps == 0 && controller.hasImage;
        final dotColor = fps >= 20
            ? context.status.success
            : (fps >= 10
                  ? context.status.warning
                  : (idle
                        ? context.status.success.withAlpha(170)
                        : colorScheme.onSurfaceVariant));
        final res = controller.height > 0 ? '${controller.height}p · ' : '';
        final fpsLabel = idle ? 'Tĩnh' : '$fps FPS';
        return Container(
          key: const Key('screen-fps-badge'),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: colorScheme.surfaceContainerLowest.withAlpha(205),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: colorScheme.outlineVariant.withAlpha(140),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  color: dotColor,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                '$res$fpsLabel',
                style: textTheme.labelSmall?.copyWith(
                  color: colorScheme.onSurface,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
