import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/widgets/throttled_linear_progress.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/asr/domain/asr_entities.dart';
import 'package:muop_agent/features/asr/domain/asr_execution_mode.dart';
import 'package:muop_agent/features/asr/presentation/voice_composer_controller.dart';

/// Nút bấm micro trong ô nhập chat:
/// - Rảnh: biểu tượng micro mảnh gọn đồng bộ với nút đính kèm / hẹn giờ.
/// - Đang bật / đang hoàn tất: vòng xoay [ThrottledSpinner] khóa chống bấm đúp.
/// - Đang ghi âm: nút tròn đỏ với biểu tượng Dừng kèm vòng nhịp dùng [ThrottledTicker].
class ComposerMicButton extends StatefulWidget {
  const ComposerMicButton({
    super.key,
    required this.controller,
    required this.enabled,
    this.size = 32,
  });

  final VoiceComposerController controller;
  final bool enabled;
  final double size;

  @override
  State<ComposerMicButton> createState() => _ComposerMicButtonState();
}

class _ComposerMicButtonState extends State<ComposerMicButton> {
  final ThrottledTicker _pulseTicker = ThrottledTicker()
    ..period = const Duration(milliseconds: 1400);

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_syncTicker);
  }

  @override
  void didUpdateWidget(covariant ComposerMicButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_syncTicker);
      widget.controller.addListener(_syncTicker);
    }
    _syncTicker();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTicker();
  }

  void _syncTicker() {
    if (!mounted) return;
    final shouldPulse =
        widget.controller.isRecording &&
        !reduceMotionOf(context) &&
        tickerEnabledOf(context);
    if (shouldPulse) {
      _pulseTicker.start(interval: const Duration(milliseconds: 80));
    } else {
      _pulseTicker.reset();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_syncTicker);
    _pulseTicker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final colorScheme = Theme.of(context).colorScheme;
        final phase = widget.controller.phase;
        final isRecording = phase == VoiceInputPhase.recording;
        final isTransitioning =
            phase == VoiceInputPhase.starting ||
            phase == VoiceInputPhase.finalizing;

        final tooltip = switch (phase) {
          VoiceInputPhase.idle => 'Nhập bằng giọng nói (TinyASR)',
          VoiceInputPhase.starting => 'Đang bật micro…',
          VoiceInputPhase.recording => 'Dừng ghi âm và chèn chữ',
          VoiceInputPhase.finalizing => 'Đang hoàn tất nhận dạng…',
        };

        final VoidCallback? onPressed =
            (!widget.enabled && !isRecording) || isTransitioning
                ? null
                : () => widget.controller.toggleRecording();

        if (isRecording) {
          return SizedBox(
            width: widget.size,
            height: widget.size,
            child: Stack(
              alignment: Alignment.center,
              clipBehavior: Clip.none,
              children: [
                ValueListenableBuilder<double>(
                  valueListenable: _pulseTicker.phase,
                  builder: (context, phaseVal, _) {
                    final wave = 0.5 - 0.5 * math.cos(phaseVal * 2 * math.pi);
                    final levelBoost = widget.controller.audioLevel * 0.25;
                    final scale = 1.0 + (wave * 0.16) + levelBoost;
                    final opacity = (0.28 - wave * 0.18).clamp(0.08, 0.35);
                    return IgnorePointer(
                      child: Transform.scale(
                        scale: scale,
                        child: Container(
                          width: widget.size,
                          height: widget.size,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: colorScheme.error.withValues(alpha: opacity),
                          ),
                        ),
                      ),
                    );
                  },
                ),
                IconButton.filled(
                  key: const Key('composer-mic-button'),
                  tooltip: tooltip,
                  onPressed: onPressed,
                  style: IconButton.styleFrom(
                    backgroundColor: colorScheme.error,
                    foregroundColor: colorScheme.onError,
                    minimumSize: Size(widget.size, widget.size),
                    maximumSize: Size(widget.size, widget.size),
                    shape: const CircleBorder(),
                    padding: EdgeInsets.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  icon: const Icon(Icons.stop_rounded, size: 16),
                ),
              ],
            ),
          );
        }

        return IconButton(
          key: const Key('composer-mic-button'),
          tooltip: tooltip,
          onPressed: onPressed,
          style: IconButton.styleFrom(
            minimumSize: Size(widget.size, widget.size),
            maximumSize: Size(widget.size, widget.size),
            padding: EdgeInsets.zero,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          icon: isTransitioning
              ? ThrottledSpinner(
                  key: const Key('composer-mic-spinner'),
                  size: 16,
                  strokeWidth: 2,
                  color: colorScheme.primary,
                )
              : Icon(
                  Icons.mic_none_rounded,
                  size: 19,
                  color: widget.controller.needsModelDownload
                      ? colorScheme.primary
                      : colorScheme.onSurfaceVariant,
                ),
        );
      },
    );
  }
}

/// Thanh trạng thái tại chỗ ngay phía trên khung chat (không dùng hộp thoại tự bật):
/// hiển thị đang bật micro, đang nghe + nguồn xử lý (Cục bộ / Máy chủ) + vạch sóng +
/// thời gian + nút Hủy/Xong, đang tải mô hình TinyASR kèm tiến độ %, hoặc lỗi rõ bằng tiếng Việt.
class VoiceComposerBanner extends StatefulWidget {
  const VoiceComposerBanner({
    super.key,
    required this.controller,
    required this.isMobile,
    this.executionMode,
  });

  final VoiceComposerController controller;
  final bool isMobile;

  /// Nếu bỏ trống sẽ đọc và theo dõi chế độ đang chọn trên [AppDependencies.asr].
  final AsrExecutionMode? executionMode;

  @override
  State<VoiceComposerBanner> createState() => _VoiceComposerBannerState();
}

class _VoiceComposerBannerState extends State<VoiceComposerBanner> {
  late AsrExecutionMode _mode;
  StreamSubscription<AsrExecutionMode>? _modeSub;

  @override
  void initState() {
    super.initState();
    _syncModeSubscription();
  }

  @override
  void didUpdateWidget(covariant VoiceComposerBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.executionMode != widget.executionMode) {
      _syncModeSubscription();
    }
  }

  void _syncModeSubscription() {
    unawaited(_modeSub?.cancel());
    _modeSub = null;
    if (widget.executionMode != null) {
      _mode = widget.executionMode!;
      return;
    }
    _mode = AppDependencies.asr.mode;
    _modeSub = AppDependencies.asr.modeStream.listen((next) {
      if (!mounted || next == _mode) return;
      setState(() => _mode = next);
    });
  }

  @override
  void dispose() {
    unawaited(_modeSub?.cancel());
    super.dispose();
  }

  String get _modeLabel => _mode == AsrExecutionMode.local ? 'Cục bộ' : 'Máy chủ';

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final reduceMotion = reduceMotionOf(context);
        final animDuration = reduceMotion
            ? Duration.zero
            : const Duration(milliseconds: 200);

        final Widget content = widget.controller.hasBanner
            ? _buildBody(context)
            : const SizedBox.shrink(key: ValueKey('voice-banner-idle'));

        final switcher = AnimatedSwitcher(
          duration: animDuration,
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeInCubic,
          transitionBuilder: (child, anim) =>
              reduceMotion ? child : FadeTransition(opacity: anim, child: child),
          child: content,
        );

        if (reduceMotion) return switcher;
        return AnimatedSize(
          duration: animDuration,
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: switcher,
        );
      },
    );
  }

  Widget _buildBody(BuildContext context) {
    final controller = widget.controller;
    final isMobile = widget.isMobile;
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);

    final phase = controller.phase;
    final isRecording = phase == VoiceInputPhase.recording;
    final isBusy =
        phase == VoiceInputPhase.starting ||
        phase == VoiceInputPhase.finalizing;
    final isDownloading = controller.isDownloading;
    final needsDownload = controller.needsModelDownload;
    final hasError = controller.errorMessage.isNotEmpty;

    final Color accent;
    final String stateKey;
    if (isRecording) {
      accent = colorScheme.error;
      stateKey = 'voice-recording';
    } else if (hasError) {
      accent = colorScheme.error;
      stateKey = 'voice-error';
    } else {
      accent = colorScheme.primary;
      stateKey = isDownloading
          ? 'voice-downloading'
          : needsDownload
          ? 'voice-missing-model'
          : 'voice-busy-${phase.name}';
    }

    final bgColor = highContrast
        ? colorScheme.surfaceContainerHigh
        : accent.withValues(alpha: isDark ? 0.14 : 0.08);
    final borderColor = highContrast
        ? accent
        : accent.withValues(alpha: isDark ? 0.34 : 0.22);

    return Padding(
      key: ValueKey(stateKey),
      padding: const EdgeInsets.fromLTRB(4, 2, 4, 6),
      child: Container(
        key: const Key('composer-voice-banner'),
        padding: EdgeInsets.fromLTRB(10, 6, 8, isDownloading ? 8 : 6),
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: borderColor,
            width: highContrast ? 1.2 : 0.85,
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                if (isRecording) ...[
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: colorScheme.error,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Đang nghe (${controller.activeLanguageLabel}) · $_modeLabel · ${controller.elapsedLabel}',
                      key: const Key('composer-voice-status-text'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurface,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (!isMobile) ...[
                    const SizedBox(width: 8),
                    _AudioLevelBars(
                      level: controller.audioLevel,
                      color: colorScheme.error,
                    ),
                  ],
                  const SizedBox(width: 6),
                  TextButton(
                    key: const Key('composer-voice-cancel-button'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      foregroundColor: colorScheme.onSurfaceVariant,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      minimumSize: const Size(0, 28),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () => controller.cancelRecording(),
                    child: const Text(
                      'Hủy',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                    ),
                  ),
                  const SizedBox(width: 4),
                  FilledButton(
                    key: const Key('composer-voice-done-button'),
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      backgroundColor: colorScheme.error,
                      foregroundColor: colorScheme.onError,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      minimumSize: const Size(0, 28),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () => controller.stopAndCommit(),
                    child: const Text(
                      'Xong',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                    ),
                  ),
                ] else if (isBusy) ...[
                  ThrottledSpinner(size: 14, strokeWidth: 2, color: accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      phase == VoiceInputPhase.starting
                          ? 'Đang bật micro…'
                          : 'Đang hoàn tất nhận dạng TinyASR…',
                      key: const Key('composer-voice-status-text'),
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurface,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ] else if (isDownloading) ...[
                  ThrottledSpinner(size: 14, strokeWidth: 2, color: accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _downloadingLabel(),
                      key: const Key('composer-voice-status-text'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurface,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ] else if (needsDownload) ...[
                  Icon(Icons.download_for_offline_outlined, size: 16, color: accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _mode == AsrExecutionMode.local
                          ? 'Chưa tải mô hình TinyASR cục bộ (${controller.activeLanguageLabel} · ~35 MB).'
                          : 'Chưa tải mô hình TinyASR trên máy chủ (${controller.activeLanguageLabel} · ~35 MB).',
                      key: const Key('composer-voice-status-text'),
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurface,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  FilledButton.tonal(
                    key: const Key('composer-voice-download-button'),
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      minimumSize: const Size(0, 28),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () => controller.downloadModel(),
                    child: const Text(
                      'Tải mô hình',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Đóng',
                    iconSize: 16,
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                    onPressed: controller.dismissBanner,
                    icon: Icon(
                      Icons.close_rounded,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ] else ...[
                  Icon(Icons.mic_off_outlined, size: 16, color: accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      controller.errorMessage,
                      key: const Key('composer-voice-status-text'),
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.error,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Đóng',
                    iconSize: 16,
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                    onPressed: controller.dismissBanner,
                    icon: Icon(
                      Icons.close_rounded,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
            if (isDownloading) ...[
              const SizedBox(height: 6),
              _buildDownloadBar(colorScheme),
            ],
          ],
        ),
      ),
    );
  }

  String _downloadingLabel() {
    final st = widget.controller.status;
    if (st == null || !st.downloading) {
      return _mode == AsrExecutionMode.local
          ? 'Đang bắt đầu tải mô hình TinyASR cục bộ…'
          : 'Đang bắt đầu tải mô hình TinyASR…';
    }
    final pct = (st.downloadProgress * 100).round().clamp(0, 100);
    final rawStage = st.downloadStage.trim();
    final stage = rawStage.isNotEmpty && rawStage != 'starting'
        ? rawStage
        : _mode == AsrExecutionMode.local
        ? 'Đang tải mô hình TinyASR cục bộ (${st.languageLabel})…'
        : 'Đang tải mô hình TinyASR (${st.languageLabel})…';
    return pct > 0 ? '$stage $pct%' : stage;
  }

  Widget _buildDownloadBar(ColorScheme colorScheme) {
    final st = widget.controller.status;
    final progress = st?.downloadProgress ?? 0.0;
    if (st != null && st.downloading && progress > 0.01 && progress < 1.0) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: LinearProgressIndicator(
          value: progress,
          minHeight: 3,
          color: colorScheme.primary,
          backgroundColor: colorScheme.primary.withValues(alpha: 0.16),
        ),
      );
    }
    return ThrottledLinearProgress(
      minHeight: 3,
      color: colorScheme.primary,
    );
  }
}

class _AudioLevelBars extends StatelessWidget {
  const _AudioLevelBars({required this.level, required this.color});

  final double level;
  final Color color;

  static const _weights = [0.45, 0.8, 1.0, 0.72, 0.5];

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 16,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          for (var i = 0; i < _weights.length; i++) ...[
            if (i > 0) const SizedBox(width: 2),
            Container(
              width: 2.5,
              height: (4.0 + level * 12.0 * _weights[i]).clamp(4.0, 16.0),
              decoration: BoxDecoration(
                color: color.withValues(alpha: 0.75 + level * 0.25),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
