import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/chat/domain/model_groups.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';

/// Nhãn tiếng Việt cho vai trò cấp bậc [OfficeRank].
String officeRankLabel(OfficeRank rank) => switch (rank) {
  OfficeRank.manager => 'Trưởng phòng',
  OfficeRank.leader => 'Cấp cao',
  OfficeRank.staff => 'Nhân viên',
  OfficeRank.qc => 'QC',
  OfficeRank.assistant => 'Trợ lý',
};

/// Nhãn tiếng Việt cho hoạt động [OfficeActivity].
String officeActivityLabel(OfficeActivity activity) => switch (activity) {
  OfficeActivity.idle => 'Đang nghỉ',
  OfficeActivity.waiting => 'Đang chờ',
  OfficeActivity.receivingBrief => 'Nhận việc',
  OfficeActivity.walkingToDesk => 'Đang di chuyển',
  OfficeActivity.working => 'Đang làm việc',
  OfficeActivity.delivering => 'Đang bàn giao',
  OfficeActivity.awaitingReview => 'Chờ kiểm tra',
  OfficeActivity.inspecting => 'Đang kiểm tra',
  OfficeActivity.reporting => 'Đang báo cáo',
  OfficeActivity.handingOver => 'Đang giao việc',
  OfficeActivity.done => 'Hoàn tất',
  OfficeActivity.blocked => 'Bị chặn',
  OfficeActivity.failed => 'Lỗi',
};

/// Nhãn tiếng Việt cho hoạt động giải trí [OfficeLoungeAction].
String officeLoungeActionLabel(OfficeLoungeAction action) => switch (action) {
  OfficeLoungeAction.coffee => 'uống cà phê',
  OfficeLoungeAction.movie => 'xem phim',
  OfficeLoungeAction.chat => 'trò chuyện',
};

/// Nhãn tiếng Việt cho hoạt động nghỉ ngơi NPC của trưởng phòng.
String officeManagerIdleActionLabel(OfficeManagerIdleAction action) =>
    switch (action) {
      OfficeManagerIdleAction.coffee => 'uống cà phê',
      OfficeManagerIdleAction.window => 'ngắm cảnh cửa sổ',
      OfficeManagerIdleAction.board => 'đứng xem bảng biểu',
      OfficeManagerIdleAction.sofa => 'ngồi sofa nghỉ ngơi',
    };

bool _activityHasLoopAnimation(OfficeActivity activity) => switch (activity) {
  OfficeActivity.working ||
  OfficeActivity.walkingToDesk ||
  OfficeActivity.delivering ||
  OfficeActivity.handingOver ||
  OfficeActivity.inspecting => true,
  _ => false,
};

/// Trả về `true` nếu nhân vật cần animation lặp theo chu kỳ.
///
/// Khi [decorativeAnimations] là `false`, các hoạt ảnh trang trí lúc nghỉ
/// (phòng giải trí và hoạt động nghỉ NPC của trưởng phòng) không chạy lặp;
/// các hoạt động làm việc và di chuyển vẫn giữ nguyên.
bool officeSpriteNeedsLoopAnimation({
  required OfficeActor actor,
  OfficeLoungeAction? loungeAction,
  OfficeManagerIdleAction? managerIdleAction,
  bool decorativeAnimations = true,
}) {
  if (_activityHasLoopAnimation(actor.activity)) {
    return true;
  }
  if (!decorativeAnimations) {
    return false;
  }
  final activeLounge = actor.activity == OfficeActivity.done
      ? loungeAction
      : null;
  final activeManagerIdle =
      actor.rank == OfficeRank.manager && actor.activity == OfficeActivity.idle
      ? managerIdleAction
      : null;
  return activeLounge != null || activeManagerIdle != null;
}

Duration _spritePeriodFor({
  required OfficeActivity activity,
  OfficeLoungeAction? activeLounge,
  OfficeManagerIdleAction? activeManagerIdle,
}) => switch (activeLounge) {
  OfficeLoungeAction.coffee => const Duration(milliseconds: 1600),
  OfficeLoungeAction.movie => const Duration(milliseconds: 1800),
  OfficeLoungeAction.chat => const Duration(milliseconds: 1200),
  null => switch (activeManagerIdle) {
    OfficeManagerIdleAction.coffee => const Duration(milliseconds: 1600),
    OfficeManagerIdleAction.window => const Duration(milliseconds: 2400),
    OfficeManagerIdleAction.board => const Duration(milliseconds: 1800),
    OfficeManagerIdleAction.sofa => const Duration(milliseconds: 2200),
    null => switch (activity) {
      OfficeActivity.working => const Duration(milliseconds: 600),
      OfficeActivity.inspecting => const Duration(milliseconds: 1200),
      _ => const Duration(milliseconds: 800),
    },
  },
};

/// Nhân vật hoạt hình đơn giản vẽ bằng [CustomPainter] (đầu, thân, bóng đổ elip,
/// phụ kiện theo [OfficeRank] và tư thế theo [OfficeActivity]).
///
/// Animation lặp chỉ dùng [ThrottledTicker] (hoặc đồng hồ chung [sharedClockMs]
/// do lớp nhân vật cung cấp) và dừng hoàn toàn khi bật giảm chuyển động
/// ([reduceMotionOf]) hoặc khi [TickerMode] tắt.
class OfficeActorSprite extends StatefulWidget {
  const OfficeActorSprite({
    super.key,
    required this.actor,
    this.size = 52.0,
    this.fps = 12,
    this.onTap,
    this.semanticsLabel,
    this.loungeAction,
    this.managerIdleAction,
    this.faceLeft = false,
    this.ownRepaintBoundary = true,
    this.sharedClockMs,
    this.decorativeAnimations = true,
  });

  final OfficeActor actor;
  final double size;
  final int fps;
  final VoidCallback? onTap;
  final String? semanticsLabel;
  final OfficeLoungeAction? loungeAction;
  final OfficeManagerIdleAction? managerIdleAction;
  final bool faceLeft;

  /// Có tự bọc trong [RepaintBoundary] riêng hay không. Khi nằm trong
  /// `OfficeActorLayer`, lớp cha đã có một ranh giới vẽ chung nên truyền `false`.
  final bool ownRepaintBoundary;

  /// Đồng hồ mili-giây cộng dồn dùng chung từ lớp nhân vật. Khi khác `null`,
  /// sprite không tạo [ThrottledTicker] riêng mà quy đổi trực tiếp sang pha.
  final ValueListenable<int>? sharedClockMs;

  /// Cho phép hoạt ảnh trang trí (hơi nước cà phê, dấu chấm bong bóng chat,
  /// cử động nghỉ giải trí/NPC). Khi `false`, các tư thế nghỉ giữ trạng thái
  /// tĩnh như khi bật giảm chuyển động, còn đi bộ và làm việc vẫn chạy bình thường.
  final bool decorativeAnimations;

  /// Hook kiểm thử: trả về `true` nếu [state] đang sở hữu [ThrottledTicker] riêng.
  @visibleForTesting
  static bool debugHasOwnTicker(State<OfficeActorSprite> state) =>
      (state as _OfficeActorSpriteState)._ticker != null;

  /// Hook kiểm thử: trả về `true` nếu [ThrottledTicker] riêng của [state] đang chạy.
  @visibleForTesting
  static bool debugIsOwnTickerRunning(State<OfficeActorSprite> state) =>
      (state as _OfficeActorSpriteState)._ticker?.isRunning ?? false;

  @override
  State<OfficeActorSprite> createState() => _OfficeActorSpriteState();
}

class _OfficeActorSpriteState extends State<OfficeActorSprite> {
  ThrottledTicker? _ticker;
  _PhaseAdapter? _phaseAdapter;
  bool _reduceMotion = false;
  bool _tickerOn = true;

  ValueListenable<double> get _phaseListenable =>
      _phaseAdapter ?? _ticker!.phase;

  OfficeLoungeAction? get _activeLoungeAction =>
      widget.actor.activity == OfficeActivity.done ? widget.loungeAction : null;

  OfficeManagerIdleAction? get _activeManagerIdleAction =>
      widget.actor.rank == OfficeRank.manager &&
          widget.actor.activity == OfficeActivity.idle
      ? widget.managerIdleAction
      : null;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = reduceMotionOf(context);
    _tickerOn = tickerEnabledOf(context);
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant OfficeActorSprite oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.actor.activity != widget.actor.activity ||
        oldWidget.actor.rank != widget.actor.rank ||
        oldWidget.loungeAction != widget.loungeAction ||
        oldWidget.managerIdleAction != widget.managerIdleAction ||
        oldWidget.fps != widget.fps ||
        oldWidget.sharedClockMs != widget.sharedClockMs ||
        oldWidget.decorativeAnimations != widget.decorativeAnimations) {
      _syncTicker();
    }
  }

  void _syncTicker() {
    final activity = widget.actor.activity;
    final activeLounge = _activeLoungeAction;
    final activeManagerIdle = _activeManagerIdleAction;
    final hasLoop = officeSpriteNeedsLoopAnimation(
      actor: widget.actor,
      loungeAction: activeLounge,
      managerIdleAction: activeManagerIdle,
      decorativeAnimations: widget.decorativeAnimations,
    );
    final period = _spritePeriodFor(
      activity: activity,
      activeLounge: activeLounge,
      activeManagerIdle: activeManagerIdle,
    );

    final sharedClock = widget.sharedClockMs;
    if (sharedClock != null) {
      if (_ticker != null) {
        _ticker!.dispose();
        _ticker = null;
      }
      final resetToZero = _reduceMotion || !hasLoop;
      final adapter = _phaseAdapter;
      if (adapter == null) {
        _phaseAdapter = _PhaseAdapter(
          clockMs: sharedClock,
          periodMs: period.inMilliseconds,
          resetToZero: resetToZero,
          listening: _tickerOn,
        );
      } else {
        adapter.sync(
          clockMs: sharedClock,
          periodMs: period.inMilliseconds,
          resetToZero: resetToZero,
          listening: _tickerOn,
        );
      }
      return;
    }

    if (_phaseAdapter != null) {
      _phaseAdapter!.dispose();
      _phaseAdapter = null;
    }
    final ticker = _ticker ??= ThrottledTicker();
    ticker.period = period;
    if (_reduceMotion || !hasLoop) {
      ticker.reset();
      return;
    }
    if (_tickerOn) {
      final interval = Duration(
        microseconds: (1000000 / math.max(1, widget.fps)).round(),
      );
      ticker.start(interval: interval);
    } else {
      ticker.stop();
    }
  }

  @override
  void dispose() {
    _phaseAdapter?.dispose();
    _phaseAdapter = null;
    _ticker?.dispose();
    _ticker = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final actor = widget.actor;
    final activeLounge = _activeLoungeAction;
    final activeManagerIdle = _activeManagerIdleAction;

    final semantics =
        widget.semanticsLabel ??
        [
          officeRankLabel(actor.rank),
          if (actor.title.trim().isNotEmpty &&
              actor.title.trim() != officeRankLabel(actor.rank))
            actor.title.trim(),
          if (actor.provider.trim().isNotEmpty) actor.provider.trim(),
          if (activeLounge != null)
            officeLoungeActionLabel(activeLounge)
          else if (activeManagerIdle != null)
            officeManagerIdleActionLabel(activeManagerIdle)
          else
            officeActivityLabel(actor.activity),
        ].join(', ');

    final paintBox = SizedBox(
      width: widget.size,
      height: widget.size,
      child: CustomPaint(
        key: ValueKey('office-actor-paint-${actor.id}'),
        painter: OfficeActorSpritePainter(
          actor: actor,
          phase: _phaseListenable,
          scheme: scheme,
          status: status,
          isDark: isDark,
          loungeAction: activeLounge,
          managerIdleAction: activeManagerIdle,
          faceLeft: widget.faceLeft,
          decorativeAnimations: widget.decorativeAnimations,
        ),
      ),
    );
    final sprite = widget.ownRepaintBoundary
        ? RepaintBoundary(child: paintBox)
        : paintBox;

    final interactive = widget.onTap == null
        ? sprite
        : GestureDetector(
            onTap: widget.onTap,
            behavior: HitTestBehavior.opaque,
            child: sprite,
          );

    return Semantics(
      button: widget.onTap != null,
      enabled: widget.onTap != null,
      label: semantics,
      child: ExcludeSemantics(child: interactive),
    );
  }
}

/// Bộ chuyển đổi nhẹ nghe đồng hồ mili-giây chung từ lớp nhân vật và quy đổi
/// thành pha [0, 1) theo chu kỳ hoạt động của từng sprite.
class _PhaseAdapter extends ValueNotifier<double> {
  _PhaseAdapter({
    required ValueListenable<int> clockMs,
    required int periodMs,
    required bool resetToZero,
    required bool listening,
  }) : _clockMs = clockMs,
       _periodMs = math.max(1, periodMs),
       _listening = listening && !resetToZero,
       super(
         resetToZero ? 0.0 : _phaseFor(clockMs.value, math.max(1, periodMs)),
       ) {
    if (_listening) {
      _clockMs.addListener(_onClockTick);
    }
  }

  ValueListenable<int> _clockMs;
  int _periodMs;
  bool _listening;

  static double _phaseFor(int ms, int periodMs) {
    final safePeriod = math.max(1, periodMs);
    return (ms % safePeriod) / safePeriod;
  }

  void sync({
    required ValueListenable<int> clockMs,
    required int periodMs,
    required bool resetToZero,
    required bool listening,
  }) {
    final safePeriod = math.max(1, periodMs);
    final nextListening = listening && !resetToZero;
    final clockChanged = !identical(_clockMs, clockMs);

    if (_listening && (clockChanged || !nextListening)) {
      _clockMs.removeListener(_onClockTick);
    }
    final wasListening = _listening;
    _clockMs = clockMs;
    _periodMs = safePeriod;
    _listening = nextListening;
    if (_listening && (!wasListening || clockChanged)) {
      _clockMs.addListener(_onClockTick);
    }

    if (resetToZero) {
      value = 0.0;
    } else if (_listening) {
      value = _phaseFor(_clockMs.value, _periodMs);
    }
  }

  void _onClockTick() {
    value = _phaseFor(_clockMs.value, _periodMs);
  }

  @override
  void dispose() {
    if (_listening) {
      _clockMs.removeListener(_onClockTick);
      _listening = false;
    }
    super.dispose();
  }
}

/// Painter vẽ [OfficeActorSprite] dựa trên [phase] từ [ThrottledTicker].
class OfficeActorSpritePainter extends CustomPainter {
  OfficeActorSpritePainter({
    required this.actor,
    required this.phase,
    required this.scheme,
    required this.status,
    required this.isDark,
    this.loungeAction,
    this.managerIdleAction,
    this.faceLeft = false,
    this.decorativeAnimations = true,
  }) : super(repaint: phase);

  final OfficeActor actor;
  final ValueListenable<double> phase;
  final ColorScheme scheme;
  final AppStatusColors status;
  final bool isDark;
  final OfficeLoungeAction? loungeAction;
  final OfficeManagerIdleAction? managerIdleAction;
  final bool faceLeft;
  final bool decorativeAnimations;

  Color _bodyColor() {
    final raw = switch (actor.provider.trim().toLowerCase()) {
      'claude-cli' => scheme.primary,
      'agy' => scheme.tertiary,
      'codex' => scheme.secondary,
      kOpencodeProvider =>
        Color.lerp(scheme.tertiary, scheme.secondary, 0.5) ?? scheme.tertiary,
      _ => scheme.surfaceContainerHighest,
    };
    if (actor.activity == OfficeActivity.idle ||
        actor.activity == OfficeActivity.waiting) {
      return Color.lerp(raw, scheme.surfaceContainerHigh, 0.24) ?? raw;
    }
    return raw;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final s = math.min(size.width, size.height);
    final cx = size.width / 2;
    final groundY = size.height * 0.87;
    final scale = switch (actor.rank) {
      OfficeRank.assistant => 0.72,
      OfficeRank.manager => 1.04,
      _ => 0.96,
    };

    final t = phase.value;
    final decoT = decorativeAnimations ? t : 0.0;
    final angle = t * math.pi * 2;
    final decoAngle = decoT * math.pi * 2;
    final activity = actor.activity;
    final activeLounge = activity == OfficeActivity.done ? loungeAction : null;
    final activeManagerIdle =
        actor.rank == OfficeRank.manager && activity == OfficeActivity.idle
        ? managerIdleAction
        : null;
    final isSitting =
        activeLounge == OfficeLoungeAction.movie ||
        activeManagerIdle == OfficeManagerIdleAction.sofa;
    final isWalking =
        activity == OfficeActivity.walkingToDesk ||
        activity == OfficeActivity.delivering ||
        activity == OfficeActivity.handingOver;
    final isWorking = activity == OfficeActivity.working;
    final isInspecting = activity == OfficeActivity.inspecting;

    final walkCycle = isWalking ? math.sin(angle) : 0.0;
    final bodyBounce = isWalking ? -math.sin(angle).abs() * s * 0.035 : 0.0;
    final typeBobL = isWorking ? math.sin(angle * 2) * s * 0.025 : 0.0;
    final typeBobR = isWorking ? -math.sin(angle * 2) * s * 0.025 : 0.0;
    final inspectWave = isInspecting ? math.sin(angle) * 0.18 : 0.0;
    final sitDrop = isSitting ? s * 0.12 : 0.0;
    final relaxBreathe =
        (activeManagerIdle == OfficeManagerIdleAction.sofa ||
                activeManagerIdle == OfficeManagerIdleAction.window) &&
            decoT != 0.0
        ? math.sin(decoAngle) * s * 0.012
        : 0.0;

    final bodyColor = _bodyColor();
    final outlineColor = scheme.outline.withValues(alpha: isDark ? 0.80 : 0.65);
    final skinBase = isDark
        ? (Color.lerp(scheme.surfaceContainerHighest, scheme.onSurface, 0.74) ??
              scheme.onSurface)
        : (Color.lerp(scheme.surface, scheme.onSurface, 0.06) ??
              scheme.surface);
    final headColor = Color.alphaBlend(
      status.warning.withValues(alpha: 0.16),
      skinBase,
    );
    final eyeColor = isDark ? scheme.surfaceContainerLowest : scheme.onSurface;
    final shadowColor = scheme.shadow.withValues(alpha: isDark ? 0.42 : 0.20);

    // 1. Bóng đổ elip dưới chân.
    final shadowScale = isWalking ? (1.0 - math.sin(angle).abs() * 0.12) : 1.0;
    final shadowWidthFactor = isSitting ? 0.50 : 0.44;
    final shadowRect = Rect.fromCenter(
      center: Offset(cx, groundY),
      width: s * shadowWidthFactor * scale * shadowScale,
      height: s * 0.12 * scale,
    );
    canvas.drawOval(shadowRect, Paint()..color = shadowColor);

    canvas.save();
    canvas.translate(cx, groundY + bodyBounce);
    canvas.scale(faceLeft ? -scale : scale, scale);

    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(1.0, s * 0.024)
      ..color = outlineColor;

    // 2. Chân (ngồi gấp chân về phía trước khi xem phim / ngồi sofa; bước chân khi di chuyển).
    final legPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(2.2, s * 0.075)
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..color =
          Color.lerp(bodyColor, scheme.onSurface, isDark ? 0.12 : 0.28) ??
          bodyColor;
    if (isSitting) {
      final backLeg = Path()
        ..moveTo(-s * 0.05, -s * 0.11)
        ..lineTo(s * 0.11, -s * 0.11)
        ..lineTo(s * 0.14, -s * 0.02);
      final frontLeg = Path()
        ..moveTo(s * 0.03, -s * 0.10)
        ..lineTo(s * 0.18, -s * 0.09)
        ..lineTo(s * 0.21, -s * 0.01);
      canvas.drawPath(backLeg, legPaint);
      canvas.drawPath(frontLeg, legPaint);
    } else {
      final legTopY = -s * 0.18;
      final leftFootOffset = walkCycle * s * 0.065;
      final rightFootOffset = -walkCycle * s * 0.065;
      canvas.drawLine(
        Offset(-s * 0.08, legTopY),
        Offset(
          -s * 0.08 + leftFootOffset,
          -s * 0.02 - (leftFootOffset.abs() * 0.18),
        ),
        legPaint,
      );
      canvas.drawLine(
        Offset(s * 0.08, legTopY),
        Offset(
          s * 0.08 + rightFootOffset,
          -s * 0.02 - (rightFootOffset.abs() * 0.18),
        ),
        legPaint,
      );
    }

    // 3. Thân nhân vật (bo tròn theo màu provider; hạ thấp khi ngồi).
    final torsoRect = Rect.fromCenter(
      center: Offset(0, -s * 0.34 + sitDrop + relaxBreathe),
      width: s * 0.38,
      height: s * 0.34,
    );
    final torsoRRect = RRect.fromRectAndCorners(
      torsoRect,
      topLeft: Radius.circular(s * 0.16),
      topRight: Radius.circular(s * 0.16),
      bottomLeft: Radius.circular(s * 0.10),
      bottomRight: Radius.circular(s * 0.10),
    );
    canvas.drawRRect(torsoRRect, Paint()..color = bodyColor);
    // Ánh nhẹ phần trên thân để tạo khối.
    final sheenRect = Rect.fromLTWH(
      torsoRect.left + s * 0.04,
      torsoRect.top + s * 0.03,
      torsoRect.width - s * 0.08,
      torsoRect.height * 0.36,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(sheenRect, Radius.circular(s * 0.08)),
      Paint()..color = scheme.onPrimary.withValues(alpha: 0.14),
    );
    canvas.drawRRect(torsoRRect, stroke);

    // 4. Phụ kiện theo cấp bậc (OfficeRank) trên thân.
    _drawRankAccessoryOnTorso(canvas, s, torsoRect, outlineColor);

    // 5. Tay & tư thế theo hoạt động (OfficeActivity, OfficeLoungeAction hoặc OfficeManagerIdleAction).
    if (activeLounge != null) {
      _drawLoungeArmsAndProps(
        canvas: canvas,
        s: s,
        torsoRect: torsoRect,
        bodyColor: bodyColor,
        outlineColor: outlineColor,
        action: activeLounge,
        t: decoT,
        angle: decoAngle,
      );
    } else if (activeManagerIdle != null) {
      _drawManagerIdleArmsAndProps(
        canvas: canvas,
        s: s,
        torsoRect: torsoRect,
        bodyColor: bodyColor,
        outlineColor: outlineColor,
        action: activeManagerIdle,
        t: decoT,
        angle: decoAngle,
      );
    } else {
      _drawArmsAndProps(
        canvas: canvas,
        s: s,
        torsoRect: torsoRect,
        bodyColor: bodyColor,
        outlineColor: outlineColor,
        typeBobL: typeBobL,
        typeBobR: typeBobR,
        walkCycle: walkCycle,
        inspectWave: inspectWave,
        t: t,
      );
    }

    // 6. Đầu + nét mặt đơn giản.
    final headRadius = s * 0.175;
    final headCenter = Offset(0, -s * 0.64 + sitDrop + relaxBreathe);
    canvas.drawCircle(headCenter, headRadius, Paint()..color = headColor);
    canvas.drawCircle(headCenter, headRadius, stroke);

    final eyePaint = Paint()..color = eyeColor;
    final (eyeShiftX, eyeShiftY) = switch (activeLounge) {
      OfficeLoungeAction.movie => (headRadius * 0.22, -headRadius * 0.08),
      OfficeLoungeAction.chat => (headRadius * 0.14, 0.0),
      OfficeLoungeAction.coffee => (headRadius * 0.10, 0.0),
      null => switch (activeManagerIdle) {
        OfficeManagerIdleAction.coffee => (headRadius * 0.12, 0.0),
        OfficeManagerIdleAction.window => (
          headRadius * 0.24,
          -headRadius * 0.10,
        ),
        OfficeManagerIdleAction.board => (
          headRadius * 0.22,
          -headRadius * 0.14,
        ),
        OfficeManagerIdleAction.sofa => (headRadius * 0.08, 0.0),
        null => (0.0, 0.0),
      },
    };
    final eyeY = headCenter.dy - headRadius * 0.05 + eyeShiftY;
    final eyeDx = headRadius * 0.34;
    final eyeR = math.max(1.2, s * 0.025);
    if (activeManagerIdle == OfficeManagerIdleAction.sofa) {
      // Mắt nhắm nhẹ thư giãn khi ngồi sofa nghỉ ngơi.
      final closedEyePaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(1.1, s * 0.024)
        ..strokeCap = StrokeCap.round
        ..color = eyeColor;
      for (final dx in [-eyeDx, eyeDx]) {
        canvas.drawArc(
          Rect.fromCenter(
            center: Offset(dx + eyeShiftX, eyeY + eyeR * 0.35),
            width: eyeR * 2.4,
            height: eyeR * 1.6,
          ),
          math.pi,
          math.pi,
          false,
          closedEyePaint,
        );
      }
    } else {
      canvas.drawCircle(Offset(-eyeDx + eyeShiftX, eyeY), eyeR, eyePaint);
      canvas.drawCircle(Offset(eyeDx + eyeShiftX, eyeY), eyeR, eyePaint);
    }

    final mouthPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(1.0, s * 0.022)
      ..strokeCap = StrokeCap.round
      ..color = eyeColor.withValues(alpha: 0.85);
    final mouthY = headCenter.dy + headRadius * 0.36;
    if (activeLounge == OfficeLoungeAction.chat &&
        decoT != 0.0 &&
        math.sin(decoAngle * 2) > 0.25) {
      canvas.drawOval(
        Rect.fromCenter(
          center: Offset(eyeShiftX * 0.6, mouthY - headRadius * 0.04),
          width: headRadius * 0.30,
          height: headRadius * 0.22,
        ),
        Paint()..color = eyeColor.withValues(alpha: 0.80),
      );
    } else if (activity == OfficeActivity.done ||
        activeManagerIdle == OfficeManagerIdleAction.coffee ||
        activeManagerIdle == OfficeManagerIdleAction.window ||
        activeManagerIdle == OfficeManagerIdleAction.sofa) {
      canvas.drawArc(
        Rect.fromCenter(
          center: Offset(eyeShiftX * 0.5, mouthY - headRadius * 0.08),
          width: headRadius * 0.44,
          height: headRadius * 0.30,
        ),
        0.15 * math.pi,
        0.70 * math.pi,
        false,
        mouthPaint,
      );
    } else if (activity == OfficeActivity.failed ||
        activity == OfficeActivity.blocked) {
      canvas.drawArc(
        Rect.fromCenter(
          center: Offset(0, mouthY + headRadius * 0.10),
          width: headRadius * 0.40,
          height: headRadius * 0.24,
        ),
        1.15 * math.pi,
        0.70 * math.pi,
        false,
        mouthPaint,
      );
    } else {
      canvas.drawLine(
        Offset(-headRadius * 0.18, mouthY),
        Offset(headRadius * 0.18, mouthY),
        mouthPaint,
      );
    }

    // Bong bóng lời nói phía trên đầu khi trò chuyện trong phòng giải trí.
    if (activeLounge == OfficeLoungeAction.chat) {
      _drawChatBubble(
        canvas: canvas,
        s: s,
        outlineColor: outlineColor,
        t: decoT,
      );
    } else if (activeManagerIdle == OfficeManagerIdleAction.board) {
      _drawChartBubble(
        canvas: canvas,
        s: s,
        outlineColor: outlineColor,
        t: decoT,
      );
    } else if (activeManagerIdle == OfficeManagerIdleAction.window) {
      _drawWindowGlints(canvas: canvas, s: s, t: decoT, angle: decoAngle);
    } else if (activeManagerIdle == OfficeManagerIdleAction.sofa) {
      _drawSofaRestCue(canvas: canvas, s: s, t: decoT, angle: decoAngle);
    }

    canvas.restore();

    // 7. Khung tên riêng của trưởng phòng (manager) dưới chân.
    if (actor.rank == OfficeRank.manager) {
      _drawManagerNameplate(canvas, size, s, cx, groundY, outlineColor);
    }

    // 8. Biểu tượng trạng thái góc trên-phải (ẩn khi đang nghỉ giải trí / nghỉ NPC
    // để không đè lên phụ kiện/bong bóng).
    if (activeLounge == null && activeManagerIdle == null) {
      _drawStatusOverlay(canvas, size, s);
    }
  }

  void _drawRankAccessoryOnTorso(
    Canvas canvas,
    double s,
    Rect torsoRect,
    Color outlineColor,
  ) {
    switch (actor.rank) {
      case OfficeRank.manager:
        // Cổ áo chữ V sáng và cà vạt.
        final collarPath = Path()
          ..moveTo(-s * 0.075, torsoRect.top + s * 0.01)
          ..lineTo(0, torsoRect.top + s * 0.10)
          ..lineTo(s * 0.075, torsoRect.top + s * 0.01)
          ..close();
        canvas.drawPath(
          collarPath,
          Paint()..color = scheme.surface.withValues(alpha: 0.92),
        );
        final tiePath = Path()
          ..moveTo(0, torsoRect.top + s * 0.04)
          ..lineTo(s * 0.032, torsoRect.top + s * 0.11)
          ..lineTo(0, torsoRect.bottom - s * 0.05)
          ..lineTo(-s * 0.032, torsoRect.top + s * 0.11)
          ..close();
        canvas.drawPath(tiePath, Paint()..color = status.warning);
        canvas.drawPath(
          tiePath,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = math.max(0.8, s * 0.014)
            ..color = outlineColor,
        );
      case OfficeRank.leader:
        // Huy hiệu kim cương/sao gắn ngực trái.
        final badgeCenter = Offset(
          torsoRect.left + torsoRect.width * 0.28,
          torsoRect.top + torsoRect.height * 0.42,
        );
        final r = s * 0.058;
        final badge = Path()
          ..moveTo(badgeCenter.dx, badgeCenter.dy - r)
          ..lineTo(badgeCenter.dx + r * 0.85, badgeCenter.dy)
          ..lineTo(badgeCenter.dx, badgeCenter.dy + r)
          ..lineTo(badgeCenter.dx - r * 0.85, badgeCenter.dy)
          ..close();
        canvas.drawPath(badge, Paint()..color = status.warning);
        canvas.drawPath(
          badge,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = math.max(0.9, s * 0.016)
            ..color = outlineColor,
        );
      case OfficeRank.staff:
      case OfficeRank.assistant:
      case OfficeRank.qc:
        break;
    }
  }

  void _drawArmsAndProps({
    required Canvas canvas,
    required double s,
    required Rect torsoRect,
    required Color bodyColor,
    required Color outlineColor,
    required double typeBobL,
    required double typeBobR,
    required double walkCycle,
    required double inspectWave,
    required double t,
  }) {
    final activity = actor.activity;
    final armPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(2.2, s * 0.068)
      ..strokeCap = StrokeCap.round
      ..color = bodyColor;
    final handPaint = Paint()..color = scheme.onPrimary.withValues(alpha: 0.90);

    final shoulderY = torsoRect.top + s * 0.11;
    final leftShoulder = Offset(torsoRect.left + s * 0.02, shoulderY);
    final rightShoulder = Offset(torsoRect.right - s * 0.02, shoulderY);

    Offset leftHand;
    Offset rightHand;

    switch (activity) {
      case OfficeActivity.working:
        // Hai tay đưa ra trước gõ phím nhấp nhô theo ThrottledTicker.
        leftHand = Offset(-s * 0.12, torsoRect.bottom - s * 0.07 + typeBobL);
        rightHand = Offset(s * 0.12, torsoRect.bottom - s * 0.07 + typeBobR);
        // Màn hình máy tính nhỏ phía trước cho trưởng phòng khi làm việc máy tính.
        if (actor.rank == OfficeRank.manager) {
          final screenRect = Rect.fromCenter(
            center: Offset(0, torsoRect.bottom - s * 0.13),
            width: s * 0.30,
            height: s * 0.15,
          );
          final screenRRect = RRect.fromRectAndRadius(
            screenRect,
            Radius.circular(s * 0.026),
          );
          canvas.drawRRect(
            screenRRect,
            Paint()..color = scheme.primaryContainer.withValues(alpha: 0.92),
          );
          canvas.drawRRect(
            screenRRect,
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = math.max(0.85, s * 0.017)
              ..color = outlineColor,
          );
          // Hai vạch mã/báo cáo nhấp nháy nhẹ trên màn hình theo pha.
          final lineStroke = Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = math.max(0.9, s * 0.018)
            ..strokeCap = StrokeCap.round
            ..color = scheme.primary.withValues(alpha: 0.85);
          final progress = t == 0.0 ? 0.65 : (0.35 + ((t * 2) % 1.0) * 0.55);
          canvas.drawLine(
            Offset(screenRect.left + s * 0.04, screenRect.top + s * 0.05),
            Offset(
              screenRect.left + s * 0.04 + s * 0.18 * progress,
              screenRect.top + s * 0.05,
            ),
            lineStroke,
          );
          canvas.drawLine(
            Offset(screenRect.left + s * 0.04, screenRect.top + s * 0.10),
            Offset(screenRect.right - s * 0.06, screenRect.top + s * 0.10),
            lineStroke..color = scheme.primary.withValues(alpha: 0.55),
          );
        }
        // Thanh bàn phím mini phía trước.
        final keyBar = RRect.fromRectAndRadius(
          Rect.fromCenter(
            center: Offset(0, torsoRect.bottom - s * 0.01),
            width: s * 0.34,
            height: s * 0.065,
          ),
          Radius.circular(s * 0.03),
        );
        canvas.drawRRect(
          keyBar,
          Paint()..color = scheme.surfaceContainerHighest,
        );
        canvas.drawRRect(
          keyBar,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = math.max(0.8, s * 0.016)
            ..color = outlineColor,
        );
      case OfficeActivity.walkingToDesk:
      case OfficeActivity.delivering:
      case OfficeActivity.handingOver:
        leftHand = Offset(
          torsoRect.left - s * 0.06 - walkCycle * s * 0.04,
          torsoRect.bottom - s * 0.06 - walkCycle * s * 0.03,
        );
        rightHand = Offset(
          torsoRect.right + s * 0.06 + walkCycle * s * 0.04,
          torsoRect.bottom - s * 0.08 + walkCycle * s * 0.03,
        );
      case OfficeActivity.receivingBrief:
      case OfficeActivity.reporting:
        leftHand = Offset(
          torsoRect.left - s * 0.07,
          torsoRect.bottom - s * 0.06,
        );
        rightHand = Offset(
          torsoRect.right + s * 0.09,
          torsoRect.top - s * 0.02,
        );
      case OfficeActivity.inspecting:
        leftHand = Offset(
          torsoRect.left - s * 0.06,
          torsoRect.bottom - s * 0.06,
        );
        rightHand = Offset(
          torsoRect.right + s * 0.10,
          torsoRect.top + s * 0.08,
        );
      default:
        leftHand = Offset(
          torsoRect.left - s * 0.06,
          torsoRect.bottom - s * 0.05,
        );
        rightHand = Offset(
          torsoRect.right + s * 0.06,
          torsoRect.bottom - s * 0.05,
        );
    }

    canvas.drawLine(leftShoulder, leftHand, armPaint);
    canvas.drawLine(rightShoulder, rightHand, armPaint);
    final handR = math.max(1.5, s * 0.030);
    canvas.drawCircle(leftHand, handR, handPaint);
    canvas.drawCircle(rightHand, handR, handPaint);

    // Tài liệu cầm tay khi bàn giao / giao việc.
    if (activity == OfficeActivity.delivering ||
        activity == OfficeActivity.handingOver) {
      final docRect = Rect.fromCenter(
        center: Offset(rightHand.dx + s * 0.03, rightHand.dy - s * 0.04),
        width: s * 0.13,
        height: s * 0.16,
      );
      final docRRect = RRect.fromRectAndRadius(
        docRect,
        Radius.circular(s * 0.02),
      );
      canvas.drawRRect(docRRect, Paint()..color = scheme.surface);
      canvas.drawRRect(
        docRRect,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(0.8, s * 0.015)
          ..color = outlineColor,
      );
    }

    // Kính lúp đặc trưng của QC.
    if (actor.rank == OfficeRank.qc) {
      canvas.save();
      canvas.translate(rightHand.dx + s * 0.04, rightHand.dy - s * 0.04);
      canvas.rotate(-0.35 + inspectWave);
      final lensCenter = Offset(0, -s * 0.06);
      final lensR = s * 0.082;
      canvas.drawLine(
        Offset(0, s * 0.02),
        Offset(0, -s * 0.01),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(1.6, s * 0.038)
          ..strokeCap = StrokeCap.round
          ..color = scheme.onSurface,
      );
      canvas.drawCircle(
        lensCenter,
        lensR,
        Paint()..color = scheme.primaryContainer.withValues(alpha: 0.72),
      );
      canvas.drawCircle(
        lensCenter,
        lensR,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(1.2, s * 0.026)
          ..color = scheme.onSurface,
      );
      canvas.restore();
    }
  }

  void _drawLoungeArmsAndProps({
    required Canvas canvas,
    required double s,
    required Rect torsoRect,
    required Color bodyColor,
    required Color outlineColor,
    required OfficeLoungeAction action,
    required double t,
    required double angle,
  }) {
    final armPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(2.2, s * 0.068)
      ..strokeCap = StrokeCap.round
      ..color = bodyColor;
    final handPaint = Paint()..color = scheme.onPrimary.withValues(alpha: 0.90);
    final handR = math.max(1.5, s * 0.030);

    final shoulderY = torsoRect.top + s * 0.11;
    final leftShoulder = Offset(torsoRect.left + s * 0.02, shoulderY);
    final rightShoulder = Offset(torsoRect.right - s * 0.02, shoulderY);

    switch (action) {
      case OfficeLoungeAction.coffee:
        final sipBob = t == 0.0 ? 0.0 : math.sin(angle) * s * 0.022;
        final leftHand = Offset(
          torsoRect.left - s * 0.05,
          torsoRect.bottom - s * 0.04,
        );
        final rightHand = Offset(
          torsoRect.right + s * 0.07,
          torsoRect.top + s * 0.11 - sipBob,
        );
        canvas.drawLine(leftShoulder, leftHand, armPaint);
        canvas.drawLine(rightShoulder, rightHand, armPaint);
        canvas.drawCircle(leftHand, handR, handPaint);
        canvas.drawCircle(rightHand, handR, handPaint);
        _drawCoffeeCupWithSteam(
          canvas: canvas,
          s: s,
          hand: rightHand,
          outlineColor: outlineColor,
          t: t,
          angle: angle,
        );
      case OfficeLoungeAction.movie:
        final munchLift = t == 0.0
            ? 0.0
            : math.max(0.0, math.sin(angle)) * s * 0.075;
        final leftHand = Offset(s * 0.04, torsoRect.bottom - s * 0.05);
        final rightHand = Offset(
          s * 0.14,
          torsoRect.bottom - s * 0.10 - munchLift,
        );
        canvas.drawLine(leftShoulder, leftHand, armPaint);
        _drawPopcornBox(
          canvas: canvas,
          s: s,
          anchor: Offset(s * 0.13, torsoRect.bottom - s * 0.01),
          outlineColor: outlineColor,
        );
        canvas.drawLine(rightShoulder, rightHand, armPaint);
        canvas.drawCircle(leftHand, handR, handPaint);
        canvas.drawCircle(rightHand, handR, handPaint);
      case OfficeLoungeAction.chat:
        final gestureL = t == 0.0 ? 0.0 : -math.sin(angle) * s * 0.024;
        final gestureR = t == 0.0 ? 0.0 : math.sin(angle) * s * 0.036;
        final leftHand = Offset(
          torsoRect.left - s * 0.04,
          torsoRect.bottom - s * 0.09 + gestureL,
        );
        final rightHand = Offset(
          torsoRect.right + s * 0.09,
          torsoRect.top + s * 0.10 + gestureR,
        );
        canvas.drawLine(leftShoulder, leftHand, armPaint);
        canvas.drawLine(rightShoulder, rightHand, armPaint);
        canvas.drawCircle(leftHand, handR, handPaint);
        canvas.drawCircle(rightHand, handR, handPaint);
    }
  }

  void _drawManagerIdleArmsAndProps({
    required Canvas canvas,
    required double s,
    required Rect torsoRect,
    required Color bodyColor,
    required Color outlineColor,
    required OfficeManagerIdleAction action,
    required double t,
    required double angle,
  }) {
    final armPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(2.2, s * 0.068)
      ..strokeCap = StrokeCap.round
      ..color = bodyColor;
    final handPaint = Paint()..color = scheme.onPrimary.withValues(alpha: 0.90);
    final handR = math.max(1.5, s * 0.030);

    final shoulderY = torsoRect.top + s * 0.11;
    final leftShoulder = Offset(torsoRect.left + s * 0.02, shoulderY);
    final rightShoulder = Offset(torsoRect.right - s * 0.02, shoulderY);

    switch (action) {
      case OfficeManagerIdleAction.coffee:
        final sipBob = t == 0.0 ? 0.0 : math.sin(angle) * s * 0.026;
        final leftHand = Offset(
          torsoRect.left - s * 0.05,
          torsoRect.bottom - s * 0.04,
        );
        final rightHand = Offset(
          torsoRect.right + s * 0.07,
          torsoRect.top + s * 0.10 - sipBob,
        );
        canvas.drawLine(leftShoulder, leftHand, armPaint);
        canvas.drawLine(rightShoulder, rightHand, armPaint);
        canvas.drawCircle(leftHand, handR, handPaint);
        canvas.drawCircle(rightHand, handR, handPaint);
        _drawCoffeeCupWithSteam(
          canvas: canvas,
          s: s,
          hand: rightHand,
          outlineColor: outlineColor,
          t: t,
          angle: angle,
        );
      case OfficeManagerIdleAction.window:
        // Đứng ngắm cảnh qua cửa sổ: tay trái đặt sau/bên hông, tay phải chống cằm/ngực nhẹ.
        final sway = t == 0.0 ? 0.0 : math.sin(angle) * s * 0.018;
        final leftHand = Offset(
          torsoRect.left - s * 0.03,
          torsoRect.bottom - s * 0.06,
        );
        final rightHand = Offset(
          torsoRect.right + s * 0.05 + sway * 0.5,
          torsoRect.top + s * 0.08 - sway,
        );
        canvas.drawLine(leftShoulder, leftHand, armPaint);
        canvas.drawLine(rightShoulder, rightHand, armPaint);
        canvas.drawCircle(leftHand, handR, handPaint);
        canvas.drawCircle(rightHand, handR, handPaint);
      case OfficeManagerIdleAction.board:
        // Đứng xem bảng biểu: tay trái cầm sổ/bảng kẹp, tay phải cầm bút chỉ lên bảng.
        final pointX = t == 0.0 ? 0.0 : math.cos(angle) * s * 0.026;
        final pointY = t == 0.0 ? 0.0 : math.sin(angle) * s * 0.040;
        final leftHand = Offset(
          torsoRect.left - s * 0.04,
          torsoRect.bottom - s * 0.08,
        );
        final rightHand = Offset(
          torsoRect.right + s * 0.11 + pointX,
          torsoRect.top - s * 0.01 + pointY,
        );
        canvas.drawLine(leftShoulder, leftHand, armPaint);
        canvas.drawLine(rightShoulder, rightHand, armPaint);
        // Bảng kẹp nhỏ trên tay trái.
        final padRect = Rect.fromCenter(
          center: Offset(leftHand.dx - s * 0.03, leftHand.dy - s * 0.02),
          width: s * 0.11,
          height: s * 0.13,
        );
        final padRRect = RRect.fromRectAndRadius(
          padRect,
          Radius.circular(s * 0.018),
        );
        canvas.drawRRect(padRRect, Paint()..color = scheme.surface);
        canvas.drawRRect(
          padRRect,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = math.max(0.8, s * 0.015)
            ..color = outlineColor,
        );
        // Que/bút chỉ hướng về bảng biểu.
        canvas.drawLine(
          rightHand,
          Offset(rightHand.dx + s * 0.12, rightHand.dy - s * 0.10),
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = math.max(1.2, s * 0.024)
            ..strokeCap = StrokeCap.round
            ..color = scheme.primary,
        );
        canvas.drawCircle(leftHand, handR, handPaint);
        canvas.drawCircle(rightHand, handR, handPaint);
      case OfficeManagerIdleAction.sofa:
        // Ngồi sofa nghỉ ngơi: hai tay thả lỏng tựa lên thành/đùi, nhịp thở nhẹ.
        final relaxBob = t == 0.0 ? 0.0 : math.sin(angle) * s * 0.014;
        final leftHand = Offset(
          torsoRect.left - s * 0.08,
          torsoRect.bottom - s * 0.05 + relaxBob,
        );
        final rightHand = Offset(
          torsoRect.right + s * 0.08,
          torsoRect.bottom - s * 0.05 + relaxBob,
        );
        canvas.drawLine(leftShoulder, leftHand, armPaint);
        canvas.drawLine(rightShoulder, rightHand, armPaint);
        canvas.drawCircle(leftHand, handR, handPaint);
        canvas.drawCircle(rightHand, handR, handPaint);
    }
  }

  void _drawCoffeeCupWithSteam({
    required Canvas canvas,
    required double s,
    required Offset hand,
    required Color outlineColor,
    required double t,
    required double angle,
  }) {
    final cupCenter = Offset(hand.dx + s * 0.055, hand.dy - s * 0.02);
    final cupRect = Rect.fromCenter(
      center: cupCenter,
      width: s * 0.13,
      height: s * 0.145,
    );
    final cupRRect = RRect.fromRectAndCorners(
      cupRect,
      topLeft: Radius.circular(s * 0.018),
      topRight: Radius.circular(s * 0.018),
      bottomLeft: Radius.circular(s * 0.036),
      bottomRight: Radius.circular(s * 0.036),
    );
    final cupFill = Color.alphaBlend(
      status.warning.withValues(alpha: 0.14),
      isDark ? scheme.surfaceContainerHighest : scheme.surface,
    );
    final coffeeColor =
        Color.lerp(status.warning, scheme.onSurface, isDark ? 0.55 : 0.72) ??
        scheme.onSurface;
    final cupStroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(0.85, s * 0.018)
      ..color = outlineColor;

    // Quai cốc phía ngoài.
    canvas.drawArc(
      Rect.fromCenter(
        center: Offset(cupRect.right + s * 0.012, cupRect.center.dy),
        width: s * 0.065,
        height: s * 0.075,
      ),
      -math.pi / 2,
      math.pi,
      false,
      cupStroke,
    );
    canvas.drawRRect(cupRRect, Paint()..color = cupFill);
    // Dải cà phê nóng ở miệng cốc.
    canvas.drawRect(
      Rect.fromLTWH(
        cupRect.left + s * 0.012,
        cupRect.top + s * 0.012,
        cupRect.width - s * 0.024,
        s * 0.026,
      ),
      Paint()..color = coffeeColor,
    );
    canvas.drawRRect(cupRRect, cupStroke);

    // Hai làn hơi nước bốc nhẹ phía trên cốc (tắt khi giảm hoạt ảnh trang trí).
    if (decorativeAnimations) {
      for (var i = 0; i < 2; i++) {
        final baseX = cupCenter.dx + (i == 0 ? -s * 0.028 : s * 0.028);
        final progress = t == 0.0
            ? (i == 0 ? 0.35 : 0.70)
            : (t + i * 0.5) % 1.0;
        final lift = t == 0.0 ? 0.0 : progress * s * 0.095;
        final sway = t == 0.0 ? 0.0 : math.sin(angle + i * math.pi) * s * 0.018;
        final alpha = t == 0.0
            ? (i == 0 ? 0.44 : 0.30)
            : math.sin(progress * math.pi).clamp(0.0, 1.0) * 0.55;
        final steamBottom = cupRect.top - s * 0.02 - lift;
        final steamTop = steamBottom - s * 0.085;
        final steamPath = Path()
          ..moveTo(baseX, steamBottom)
          ..quadraticBezierTo(
            baseX - s * 0.024 + sway,
            (steamBottom + steamTop) / 2,
            baseX + s * 0.018 + sway,
            steamTop,
          );
        canvas.drawPath(
          steamPath,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = math.max(0.9, s * 0.018)
            ..strokeCap = StrokeCap.round
            ..color = scheme.onSurface.withValues(alpha: alpha),
        );
      }
    }
  }

  void _drawPopcornBox({
    required Canvas canvas,
    required double s,
    required Offset anchor,
    required Color outlineColor,
  }) {
    final topW = s * 0.16;
    final botW = s * 0.115;
    final boxH = s * 0.145;
    final topY = anchor.dy - boxH;
    final botY = anchor.dy;
    final bucket = Path()
      ..moveTo(anchor.dx - topW / 2, topY)
      ..lineTo(anchor.dx + topW / 2, topY)
      ..lineTo(anchor.dx + botW / 2, botY)
      ..lineTo(anchor.dx - botW / 2, botY)
      ..close();

    final bucketBase = isDark ? scheme.surfaceContainerHighest : scheme.surface;
    canvas.drawPath(bucket, Paint()..color = bucketBase);

    // Sọc đỏ đặc trưng hộp bắp rang rạp phim.
    final stripePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(1.2, s * 0.025)
      ..color = scheme.error.withValues(alpha: 0.85);
    canvas.drawLine(
      Offset(anchor.dx - topW * 0.20, topY + s * 0.01),
      Offset(anchor.dx - botW * 0.20, botY - s * 0.01),
      stripePaint,
    );
    canvas.drawLine(
      Offset(anchor.dx + topW * 0.20, topY + s * 0.01),
      Offset(anchor.dx + botW * 0.20, botY - s * 0.01),
      stripePaint,
    );

    canvas.drawPath(
      bucket,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(0.85, s * 0.018)
        ..color = outlineColor,
    );

    // Hạt bắp rang phồng trên miệng hộp.
    final kernelFill = Color.alphaBlend(
      status.warning.withValues(alpha: 0.44),
      scheme.surface,
    );
    final kernelPaint = Paint()..color = kernelFill;
    final kernelStroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(0.7, s * 0.014)
      ..color = outlineColor.withValues(alpha: 0.75);
    final puffs = [
      (Offset(anchor.dx - s * 0.042, topY - s * 0.012), s * 0.028),
      (Offset(anchor.dx + s * 0.042, topY - s * 0.010), s * 0.026),
      (Offset(anchor.dx, topY - s * 0.026), s * 0.032),
    ];
    for (final (center, r) in puffs) {
      canvas.drawCircle(center, r, kernelPaint);
      canvas.drawCircle(center, r, kernelStroke);
    }
  }

  void _drawChatBubble({
    required Canvas canvas,
    required double s,
    required Color outlineColor,
    required double t,
  }) {
    final bubbleRect = Rect.fromLTWH(s * 0.04, -s * 0.83, s * 0.39, s * 0.165);
    final bubbleRRect = RRect.fromRectAndRadius(
      bubbleRect,
      Radius.circular(bubbleRect.height * 0.48),
    );
    final bubbleFill = isDark
        ? scheme.surfaceContainerHighest
        : scheme.surfaceContainerHigh;
    final bubbleStroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(0.85, s * 0.018)
      ..color = outlineColor;

    // Đuôi bong bóng chỉ về phía miệng nhân vật.
    final tailPath = Path()
      ..moveTo(bubbleRect.left + s * 0.06, bubbleRect.bottom - s * 0.01)
      ..lineTo(bubbleRect.left + s * 0.01, bubbleRect.bottom + s * 0.045)
      ..lineTo(bubbleRect.left + s * 0.12, bubbleRect.bottom - s * 0.01)
      ..close();
    canvas.drawPath(tailPath, Paint()..color = bubbleFill);
    canvas.drawPath(tailPath, bubbleStroke);

    canvas.drawRRect(bubbleRRect, Paint()..color = bubbleFill);
    canvas.drawRRect(bubbleRRect, bubbleStroke);

    // 3 dấu chấm nhấp nhô luân phiên theo ThrottledTicker (đứng yên khi t == 0).
    final dotPaint = Paint()..color = scheme.primary;
    final dotR = math.max(1.2, s * 0.023);
    final center = bubbleRect.center;
    for (var i = 0; i < 3; i++) {
      final dotDx = center.dx + (i - 1) * s * 0.088;
      final wave = t == 0.0
          ? 0.0
          : math.max(0.0, math.sin((t - i / 3.0) * math.pi * 2));
      final dotDy = center.dy - wave * s * 0.030;
      canvas.drawCircle(Offset(dotDx, dotDy), dotR, dotPaint);
    }
  }

  /// Bong bóng biểu đồ nhỏ khi trưởng phòng đứng xem bảng biểu.
  void _drawChartBubble({
    required Canvas canvas,
    required double s,
    required Color outlineColor,
    required double t,
  }) {
    final bubbleRect = Rect.fromLTWH(s * 0.05, -s * 0.82, s * 0.38, s * 0.20);
    final bubbleRRect = RRect.fromRectAndRadius(
      bubbleRect,
      Radius.circular(s * 0.045),
    );
    final bubbleFill = isDark
        ? scheme.surfaceContainerHighest
        : scheme.surfaceContainerHigh;
    final bubbleStroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(0.85, s * 0.018)
      ..color = outlineColor;
    canvas.drawRRect(bubbleRRect, Paint()..color = bubbleFill);
    canvas.drawRRect(bubbleRRect, bubbleStroke);

    final pts = [
      Offset(bubbleRect.left + s * 0.06, bubbleRect.bottom - s * 0.05),
      Offset(bubbleRect.left + s * 0.14, bubbleRect.bottom - s * 0.12),
      Offset(bubbleRect.left + s * 0.22, bubbleRect.bottom - s * 0.08),
      Offset(bubbleRect.right - s * 0.06, bubbleRect.top + s * 0.05),
    ];
    final chartPath = Path()..moveTo(pts.first.dx, pts.first.dy);
    for (var i = 1; i < pts.length; i++) {
      chartPath.lineTo(pts[i].dx, pts[i].dy);
    }
    canvas.drawPath(
      chartPath,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(1.1, s * 0.022)
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..color = scheme.primary,
    );
    // Điểm nổi chạy dọc đường biểu đồ theo pha (đứng yên ở đỉnh cuối khi t == 0).
    final segProgress = t == 0.0 ? 1.0 : t;
    final scaled = segProgress * (pts.length - 1);
    final idx = scaled.floor().clamp(0, pts.length - 2);
    final localT = (scaled - idx).clamp(0.0, 1.0);
    final dot = Offset.lerp(pts[idx], pts[idx + 1], localT)!;
    canvas.drawCircle(
      dot,
      math.max(1.4, s * 0.026),
      Paint()..color = status.warning,
    );
  }

  /// Tia sáng nhẹ phía trước tầm mắt khi trưởng phòng ngắm cảnh qua cửa sổ.
  void _drawWindowGlints({
    required Canvas canvas,
    required double s,
    required double t,
    required double angle,
  }) {
    final centers = [Offset(s * 0.28, -s * 0.75), Offset(s * 0.36, -s * 0.61)];
    for (var i = 0; i < centers.length; i++) {
      final pulse = t == 0.0
          ? (i == 0 ? 0.72 : 0.45)
          : 0.30 + 0.55 * (0.5 + 0.5 * math.sin(angle + i * math.pi));
      final r = s * (i == 0 ? 0.045 : 0.032);
      final c = centers[i];
      final glintPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(1.0, s * 0.020)
        ..strokeCap = StrokeCap.round
        ..color = status.warning.withValues(alpha: pulse);
      canvas.drawLine(
        Offset(c.dx - r, c.dy),
        Offset(c.dx + r, c.dy),
        glintPaint,
      );
      canvas.drawLine(
        Offset(c.dx, c.dy - r),
        Offset(c.dx, c.dy + r),
        glintPaint,
      );
    }
  }

  /// Dấu hiệu thư giãn nhẹ nổi trên đầu khi trưởng phòng ngồi sofa nghỉ ngơi.
  void _drawSofaRestCue({
    required Canvas canvas,
    required double s,
    required double t,
    required double angle,
  }) {
    for (var i = 0; i < 2; i++) {
      final progress = t == 0.0 ? (i == 0 ? 0.30 : 0.72) : (t + i * 0.5) % 1.0;
      final lift = t == 0.0 ? i * s * 0.07 : progress * s * 0.12;
      final drift = t == 0.0
          ? i * s * 0.05
          : math.sin(angle + i * 2) * s * 0.025 + i * s * 0.05;
      final alpha = t == 0.0
          ? (i == 0 ? 0.60 : 0.38)
          : math.sin(progress * math.pi).clamp(0.0, 1.0) * 0.72;
      final origin = Offset(s * 0.18 + drift, -s * 0.62 - lift);
      final w = s * (i == 0 ? 0.075 : 0.055);
      final h = s * (i == 0 ? 0.070 : 0.050);
      final zPath = Path()
        ..moveTo(origin.dx, origin.dy - h)
        ..lineTo(origin.dx + w, origin.dy - h)
        ..lineTo(origin.dx, origin.dy)
        ..lineTo(origin.dx + w, origin.dy);
      canvas.drawPath(
        zPath,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(1.0, s * 0.020)
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..color = scheme.primary.withValues(alpha: alpha),
      );
    }
  }

  void _drawManagerNameplate(
    Canvas canvas,
    Size size,
    double s,
    double cx,
    double groundY,
    Color outlineColor,
  ) {
    final plateWidth = s * 0.62;
    final plateHeight = s * 0.13;
    final top = math.min(size.height - plateHeight - 1, groundY + s * 0.01);
    final plateRRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(cx - plateWidth / 2, top, plateWidth, plateHeight),
      Radius.circular(plateHeight * 0.42),
    );
    canvas.drawRRect(plateRRect, Paint()..color = scheme.surfaceContainerHigh);
    canvas.drawRRect(
      plateRRect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(0.8, s * 0.018)
        ..color = outlineColor,
    );
    // Dải chữ giả gọn bên trong khung tên để luôn rõ nét ở mọi kích thước nhỏ.
    final linePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(1.2, s * 0.026)
      ..strokeCap = StrokeCap.round
      ..color = scheme.onSurface.withValues(alpha: 0.78);
    final lineY = plateRRect.center.dy;
    canvas.drawLine(
      Offset(cx - plateWidth * 0.30, lineY),
      Offset(cx + plateWidth * 0.30, lineY),
      linePaint,
    );
  }

  void _drawStatusOverlay(Canvas canvas, Size size, double s) {
    final center = Offset(size.width * 0.77, size.height * 0.21);
    final r = s * 0.14;
    final rimPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(1.0, s * 0.024)
      ..color = scheme.surface;

    switch (actor.activity) {
      case OfficeActivity.failed:
        canvas.drawCircle(center, r, Paint()..color = scheme.error);
        canvas.drawCircle(center, r, rimPaint);
        final markPaint = Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(1.5, s * 0.042)
          ..strokeCap = StrokeCap.round
          ..color = scheme.onError;
        canvas.drawLine(
          Offset(center.dx, center.dy - r * 0.48),
          Offset(center.dx, center.dy + r * 0.10),
          markPaint,
        );
        canvas.drawCircle(
          Offset(center.dx, center.dy + r * 0.46),
          math.max(1.0, r * 0.16),
          Paint()..color = scheme.onError,
        );
      case OfficeActivity.done:
        canvas.drawCircle(center, r, Paint()..color = status.success);
        canvas.drawCircle(center, r, rimPaint);
        final tickPath = Path()
          ..moveTo(center.dx - r * 0.42, center.dy + r * 0.02)
          ..lineTo(center.dx - r * 0.10, center.dy + r * 0.34)
          ..lineTo(center.dx + r * 0.44, center.dy - r * 0.30);
        canvas.drawPath(
          tickPath,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = math.max(1.5, s * 0.040)
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round
            ..color = scheme.surface,
        );
      case OfficeActivity.blocked:
        canvas.drawCircle(center, r, Paint()..color = status.warning);
        canvas.drawCircle(center, r, rimPaint);
        canvas.drawLine(
          Offset(center.dx - r * 0.42, center.dy),
          Offset(center.dx + r * 0.42, center.dy),
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = math.max(1.5, s * 0.042)
            ..strokeCap = StrokeCap.round
            ..color = scheme.surface,
        );
      case OfficeActivity.reporting:
        canvas.drawCircle(
          center,
          r,
          Paint()..color = scheme.surfaceContainerHigh,
        );
        canvas.drawCircle(
          center,
          r,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = math.max(1.2, s * 0.032)
            ..color = scheme.error,
        );
        canvas.drawCircle(center, r * 0.30, Paint()..color = scheme.error);
      case OfficeActivity.awaitingReview:
        canvas.drawCircle(center, r * 0.78, Paint()..color = status.warning);
        canvas.drawCircle(center, r * 0.78, rimPaint);
      default:
        break;
    }
  }

  @override
  bool shouldRepaint(covariant OfficeActorSpritePainter old) =>
      old.actor != actor ||
      old.phase != phase ||
      old.scheme != scheme ||
      old.status != status ||
      old.isDark != isDark ||
      old.loungeAction != loungeAction ||
      old.managerIdleAction != managerIdleAction ||
      old.faceLeft != faceLeft ||
      old.decorativeAnimations != decorativeAnimations;
}
