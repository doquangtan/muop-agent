import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/interactions/domain/interaction_entities.dart';

/// Định dạng thời gian còn lại: `mm:ss` hoặc `h:mm:ss`
String formatRetryRemaining(Duration remaining) {
  if (remaining.isNegative) return '00:00';
  final total = remaining.inSeconds;
  final h = total ~/ 3600;
  final m = (total % 3600) ~/ 60;
  final s = total % 60;
  String two(int v) => v.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
}

/// Tỉ lệ thời gian còn lại của một lịch chờ: 1 lúc bắt đầu đếm, 0 khi đến giờ (đã kẹp trong [0, 1]).
double retryRemainingFraction({
  required DateTime start,
  required DateTime retryAt,
  required DateTime now,
}) {
  final total = retryAt.difference(start).inMilliseconds;
  if (total <= 0) return 0;
  final left = retryAt.difference(now).inMilliseconds;
  return (left / total).clamp(0.0, 1.0).toDouble();
}

/// Dòng mô tả căn cứ chờ: `Chờ reset quota · Phiên 5 giờ · reset 14:30`. Rỗng nếu server không gửi.
String retryWaitLine(PendingRetry retry) {
  if (retry.waitDetail.isEmpty) return '';
  final reset = retry.resetAt;
  if (reset == null) return retry.waitDetail;
  final local = reset.toLocal();
  if (!local.isAfter(DateTime.now())) return retry.waitDetail;
  String two(int v) => v.toString().padLeft(2, '0');
  return '${retry.waitDetail} · reset ${two(local.hour)}:${two(local.minute)}';
}

/// Đồng hồ đếm ngược tới giờ gửi lại, kèm vòng tiến độ (tùy chọn).
///
/// Tối ưu để không làm chậm app:
/// - Một [ThrottledTicker] (Timer, không vsync) điều khiển cả vòng lẫn chữ. Không dùng
///   `AnimationController`, nên không buộc Flutter dựng 60 khung/giây.
/// - Vòng tiến độ vẽ bằng [CustomPainter] nhận `repaint` từ ticker: chỉ phần vẽ chạy lại, cây widget không dựng lại.
/// - Chữ chỉ dựng lại khi số giây còn lại đổi (so sánh trước khi phát thông báo).
/// - Tạm dừng khi app ra nền hoặc khi cây bị ẩn ([TickerMode]); "giảm chuyển động" thì không quay mượt,
///   chữ vẫn cập nhật mỗi giây.
class RetryCountdown extends StatefulWidget {
  const RetryCountdown({
    super.key,
    required this.retryAt,
    this.startedAt,
    this.accent,
    this.textStyle,
    this.ringSize,
    this.ringChild,
    this.ringStroke = 3,
    this.gap = 8,
    this.clock,
  });

  /// Thời điểm đến giờ (lịch gửi lại hoặc tin đã hẹn giờ)
  final DateTime retryAt;

  /// Mốc bắt đầu đếm để vẽ tỉ lệ vòng; null thì tính từ lúc widget được dựng
  final DateTime? startedAt;

  /// Màu vòng và chữ đếm ngược; null thì dùng màu cảnh báo
  final Color? accent;
  final TextStyle? textStyle;

  /// Nguồn thời gian; null thì dùng `DateTime.now`. Chỉ để test đếm ngược xác định.
  final DateTime Function()? clock;

  /// Đường kính vòng tiến độ. Null thì chỉ hiện chữ.
  final double? ringSize;

  /// Nội dung đặt giữa vòng (ví dụ icon hourglass)
  final Widget? ringChild;
  final double ringStroke;
  final double gap;

  @override
  State<RetryCountdown> createState() => _RetryCountdownState();
}

class _RetryCountdownState extends State<RetryCountdown> {
  /// Nhịp vẽ vòng khi có vòng: 4 khung/giây, đủ mượt cho vòng nhỏ mà không tốn CPU
  static const Duration _ringInterval = Duration(milliseconds: 250);
  static const Duration _textInterval = Duration(seconds: 1);

  final ThrottledTicker _ticker = ThrottledTicker();
  final ValueNotifier<int> _secondsLeft = ValueNotifier<int>(0);
  late DateTime _mountedAt;
  bool _reduceMotion = false;
  bool _tickerOn = true;

  /// Mốc bắt đầu đếm: lúc client thấy lịch (từ repository), không có thì lúc widget được dựng
  DateTime get _start => widget.startedAt ?? _mountedAt;

  DateTime _now() => widget.clock?.call() ?? DateTime.now();

  @override
  void initState() {
    super.initState();
    _mountedAt = _now();
    _ticker.phase.addListener(_onTick);
    _refreshSeconds();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = reduceMotionOf(context);
    _tickerOn = tickerEnabledOf(context);
    _sync();
  }

  @override
  void didUpdateWidget(covariant RetryCountdown oldWidget) {
    super.didUpdateWidget(oldWidget);
    _refreshSeconds();
    _sync();
  }

  @override
  void dispose() {
    _ticker.phase.removeListener(_onTick);
    _ticker.dispose();
    _secondsLeft.dispose();
    super.dispose();
  }

  Duration get _interval {
    final wantsRing = widget.ringSize != null && !_reduceMotion;
    return wantsRing ? _ringInterval : _textInterval;
  }

  void _sync() {
    // Pha chỉ là tín hiệu "có nhịp mới". Period lớn để mỗi nhịp đổi giá trị pha và báo listener;
    // với period 1 giây và nhịp 1 giây, pha luôn về 0 nên không có thông báo nào.
    _ticker.period = const Duration(hours: 1);
    if (_tickerOn) {
      _ticker.start(interval: _interval);
    } else {
      _ticker.stop();
    }
  }

  int _remainingSeconds() => widget.retryAt.difference(_now()).inSeconds;

  void _refreshSeconds() {
    final value = math.max(0, _remainingSeconds());
    if (value != _secondsLeft.value) _secondsLeft.value = value;
  }

  void _onTick() => _refreshSeconds();

  @override
  Widget build(BuildContext context) {
    final warning = context.status.warning;
    final scheme = context.scheme;
    final ringSize = widget.ringSize;

    final text = ValueListenableBuilder<int>(
      valueListenable: _secondsLeft,
      builder: (context, secs, _) => Text(
        secs <= 0
            ? 'Đang gửi lại…'
            : formatRetryRemaining(Duration(seconds: secs)),
        style: widget.textStyle,
      ),
    );

    if (ringSize == null) return text;

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        RepaintBoundary(
          child: SizedBox(
            width: ringSize,
            height: ringSize,
            child: CustomPaint(
              painter: _RetryRingPainter(
                repaint: _ticker.phase,
                start: _start,
                retryAt: widget.retryAt,
                now: _now,
                color: widget.accent ?? warning,
                trackColor: scheme.outlineVariant,
                strokeWidth: widget.ringStroke,
              ),
              child: widget.ringChild == null
                  ? null
                  : Center(child: widget.ringChild),
            ),
          ),
        ),
        SizedBox(width: widget.gap),
        text,
      ],
    );
  }
}

/// Vẽ vòng tiến độ: nền mờ là cả vòng, phần màu là thời gian còn lại (cạnh tròn, chạy ngược chiều kim đồng hồ).
class _RetryRingPainter extends CustomPainter {
  _RetryRingPainter({
    required Listenable repaint,
    required this.start,
    required this.retryAt,
    required this.now,
    required this.color,
    required this.trackColor,
    required this.strokeWidth,
  }) : super(repaint: repaint);

  final DateTime start;
  final DateTime retryAt;
  final DateTime Function() now;
  final Color color;
  final Color trackColor;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    final inset = strokeWidth / 2;
    final rect = Rect.fromLTWH(
      inset,
      inset,
      size.width - strokeWidth,
      size.height - strokeWidth,
    );
    canvas.drawArc(
      rect,
      0,
      2 * math.pi,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..color = trackColor,
    );
    final fraction = retryRemainingFraction(
      start: start,
      retryAt: retryAt,
      now: now(),
    );
    if (fraction <= 0) return;
    canvas.drawArc(
      rect,
      -math.pi / 2,
      2 * math.pi * fraction,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.round
        ..color = color,
    );
  }

  @override
  bool shouldRepaint(covariant _RetryRingPainter old) =>
      old.start != start ||
      old.retryAt != retryAt ||
      old.color != color ||
      old.trackColor != trackColor ||
      old.strokeWidth != strokeWidth;
}

/// Dải đếm ngược nằm trong khung chat (phía trên ô nhập): tin đã hẹn giờ hoặc lịch tự gửi lại.
/// Có nút hủy; lịch gửi lại còn có nút gửi ngay ([onSendNow]).
class PendingSendStrip extends StatefulWidget {
  const PendingSendStrip({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.retryAt,
    required this.accent,
    required this.onCancel,
    this.startedAt,
    this.onSendNow,
    this.isMobile = false,
    this.busyLabel,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final DateTime retryAt;
  final DateTime? startedAt;
  final Color accent;
  final Future<void> Function() onCancel;

  /// Đang xử lý (đặt lịch / hủy lịch chờ máy chủ): hiện spinner và nhãn, khóa các nút.
  final String? busyLabel;

  /// Gửi ngay, bỏ qua giờ hẹn. Null thì không hiện nút.
  final Future<({bool ok, String message})> Function()? onSendNow;
  final bool isMobile;

  @override
  State<PendingSendStrip> createState() => _PendingSendStripState();
}

class _PendingSendStripState extends State<PendingSendStrip> {
  bool _sending = false;

  Future<void> _sendNow() async {
    final send = widget.onSendNow;
    if (send == null || _sending) return;
    setState(() => _sending = true);
    final result = await send();
    if (!mounted) return;
    setState(() => _sending = false);
    if (!result.ok) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(result.message),
          backgroundColor: context.scheme.error,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final accent = widget.accent;
    final isMobile = widget.isMobile;
    final sendNow = widget.onSendNow;
    final busy = widget.busyLabel != null;
    final ringSize = isMobile ? 30.0 : 34.0;

    final sendButton = sendNow == null
        ? null
        : isMobile
        ? IconButton.filledTonal(
            tooltip: 'Gửi ngay',
            visualDensity: VisualDensity.compact,
            onPressed: _sending || busy ? null : _sendNow,
            icon: _sending
                ? const ThrottledSpinner(size: 16, strokeWidth: 2)
                : const Icon(Icons.send_rounded, size: 18),
          )
        : FilledButton.tonal(
            style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
            onPressed: _sending || busy ? null : _sendNow,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _sending
                    ? const ThrottledSpinner(size: 14, strokeWidth: 2)
                    : const Icon(Icons.send_rounded, size: 16),
                const SizedBox(width: 6),
                const Text('Gửi ngay'),
              ],
            ),
          );

    // Đổi trạng thái (đếm ngược <-> đang xử lý) có animation, để người dùng thấy đang đặt/hủy lệnh
    return AnimatedContainer(
      key: const Key('pending-send-strip'),
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      padding: EdgeInsets.symmetric(
        horizontal: isMobile ? 10 : 12,
        vertical: isMobile ? 6 : 8,
      ),
      decoration: BoxDecoration(
        color: accent.withAlpha(busy ? 40 : 28),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: accent.withAlpha(busy ? 220 : 140)),
      ),
      child: Row(
        children: [
          AnimatedSwitcher(
            duration: const Duration(milliseconds: 220),
            switchInCurve: Curves.easeOutCubic,
            transitionBuilder: (child, anim) => FadeTransition(
              opacity: anim,
              child: ScaleTransition(scale: anim, child: child),
            ),
            child: busy
                ? SizedBox(
                    key: const ValueKey('busy'),
                    width: ringSize,
                    height: ringSize,
                    child: Center(
                      child: ThrottledSpinner(
                        size: ringSize - 12,
                        strokeWidth: 2.5,
                        color: accent,
                      ),
                    ),
                  )
                : KeyedSubtree(
                    key: const ValueKey('countdown'),
                    child: RetryCountdown(
                      retryAt: widget.retryAt,
                      startedAt: widget.startedAt,
                      accent: accent,
                      ringSize: ringSize,
                      ringStroke: 3,
                      gap: 8,
                      ringChild: Icon(widget.icon, size: 14, color: accent),
                      textStyle: textTheme.titleSmall?.copyWith(
                        color: accent,
                        fontWeight: FontWeight.w700,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
          ),
          SizedBox(width: isMobile ? 8 : 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  widget.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.bodyMedium?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                AnimatedSwitcher(
                  duration: const Duration(milliseconds: 220),
                  child: busy
                      ? Text(
                          widget.busyLabel!,
                          key: const ValueKey('busy-label'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.labelSmall?.copyWith(
                            color: accent,
                            fontWeight: FontWeight.w600,
                          ),
                        )
                      : widget.subtitle.isNotEmpty
                      ? Text(
                          widget.subtitle,
                          key: const ValueKey('subtitle'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        )
                      : const SizedBox.shrink(key: ValueKey('no-subtitle')),
                ),
              ],
            ),
          ),
          if (sendButton != null) ...[const SizedBox(width: 6), sendButton],
          TextButton(
            style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
            onPressed: busy ? null : () => widget.onCancel(),
            child: const Text('Hủy'),
          ),
        ],
      ),
    );
  }
}
