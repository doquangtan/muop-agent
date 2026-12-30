import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_linear_progress.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/asr/data/hybrid_asr_repository.dart';
import 'package:muop_agent/features/asr/domain/asr_entities.dart';
import 'package:muop_agent/features/asr/domain/asr_execution_mode.dart';
import 'package:muop_agent/features/asr/domain/asr_repository.dart';

/// Mục Cài đặt cho mô hình nhận dạng giọng nói TinyASR:
/// chọn nơi xử lý (Cục bộ / Máy chủ), ngôn ngữ mặc định, tải gói mô hình và xem trạng thái sẵn sàng.
class AsrSettingsSection extends StatefulWidget {
  const AsrSettingsSection({
    super.key,
    required this.serverAddress,
    this.repository,
  });

  final String serverAddress;
  final AsrRepository? repository;

  @override
  State<AsrSettingsSection> createState() => _AsrSettingsSectionState();
}

class _AsrSettingsSectionState extends State<AsrSettingsSection> {
  AsrRepository get _repo => widget.repository ?? AppDependencies.asr;

  HybridAsrRepository? get _hybridRepo {
    final repo = _repo;
    return repo is HybridAsrRepository ? repo : null;
  }

  AsrStatus? _status;
  AsrExecutionMode? _mode;
  bool _loading = true;
  bool _busyMode = false;
  AsrExecutionMode? _pendingMode;
  bool _busyLanguage = false;
  String? _busyDownloadCode;
  String _error = '';
  int _refreshToken = 0;
  StreamSubscription<AsrStatus>? _statusSub;
  StreamSubscription<AsrExecutionMode>? _modeSub;

  AsrExecutionMode get _effectiveMode => _mode ?? AsrExecutionMode.server;

  @override
  void initState() {
    super.initState();
    _bindRepository();
    unawaited(_refresh());
  }

  @override
  void didUpdateWidget(covariant AsrSettingsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldRepo = oldWidget.repository ?? AppDependencies.asr;
    if (!identical(oldRepo, _repo)) {
      _status = null;
      _loading = true;
      _busyMode = false;
      _pendingMode = null;
      _busyLanguage = false;
      _busyDownloadCode = null;
      _error = '';
      _bindRepository();
      unawaited(_refresh(clearOnNull: true));
    } else if (oldWidget.serverAddress != widget.serverAddress) {
      unawaited(_refresh());
    }
  }

  void _bindRepository() {
    unawaited(_statusSub?.cancel());
    unawaited(_modeSub?.cancel());
    _statusSub = null;
    _modeSub = null;

    final repo = _repo;
    final hybrid = _hybridRepo;
    _mode = hybrid?.mode ?? AsrExecutionMode.server;

    _statusSub = repo.statusStream.listen((st) {
      if (!mounted) return;
      setState(() {
        _status = st;
        _loading = false;
        if (!st.downloading) _busyDownloadCode = null;
        if (st.error.isNotEmpty) _error = st.error;
      });
    });

    if (hybrid != null) {
      _modeSub = hybrid.modeStream.listen((nextMode) {
        if (!mounted) return;
        final changed = nextMode != _mode;
        setState(() {
          _mode = nextMode;
        });
        if (changed && !_busyMode) {
          unawaited(_refresh(clearOnNull: true));
        }
      });
    }
  }

  @override
  void dispose() {
    unawaited(_statusSub?.cancel());
    unawaited(_modeSub?.cancel());
    super.dispose();
  }

  Future<void> _refresh({bool clearOnNull = false}) async {
    final token = ++_refreshToken;
    setState(() {
      _loading = _status == null;
      _error = '';
    });
    final fetched = await _repo.fetchStatus(widget.serverAddress);
    if (!mounted || token != _refreshToken) return;
    setState(() {
      _loading = false;
      if (fetched != null) {
        _status = fetched;
        _error = fetched.error;
      } else {
        if (clearOnNull) _status = null;
        _error = _effectiveMode == AsrExecutionMode.local
            ? 'Không tải được trạng thái TinyASR cục bộ.'
            : 'Không tải được trạng thái TinyASR từ máy chủ.';
      }
    });
  }

  Future<void> _selectMode(AsrExecutionMode next) async {
    final hybrid = _hybridRepo;
    if (hybrid == null || _busyMode) return;
    if (next == AsrExecutionMode.local && !hybrid.isLocalSupported) return;
    if (next == hybrid.mode) return;

    setState(() {
      _busyMode = true;
      _pendingMode = next;
      _busyLanguage = false;
      _busyDownloadCode = null;
      _error = '';
    });
    try {
      await hybrid.setMode(next, serverAddress: widget.serverAddress);
      if (!mounted) return;
      setState(() {
        _mode = hybrid.mode;
      });
      await _refresh(clearOnNull: true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _mode = hybrid.mode;
        _error = 'Không đổi được nơi xử lý giọng nói: $e';
      });
    } finally {
      if (mounted) {
        setState(() {
          _busyMode = false;
          _pendingMode = null;
          _mode = hybrid.mode;
        });
      }
    }
  }

  Future<void> _selectLanguage(String code) async {
    if (_busyLanguage || _busyMode) return;
    setState(() {
      _busyLanguage = true;
      _error = '';
    });
    try {
      final res = await _repo.setLanguage(widget.serverAddress, code);
      if (!mounted) return;
      setState(() {
        if (res.status != null) _status = res.status;
        if (!res.ok && res.error.isNotEmpty) _error = res.error;
      });
      unawaited(_refresh());
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Không đổi được ngôn ngữ giọng nói: $e';
      });
    } finally {
      if (mounted) {
        setState(() {
          _busyLanguage = false;
        });
      }
    }
  }

  Future<void> _downloadModel(String code) async {
    if (_busyMode || _busyDownloadCode != null || (_status?.downloading ?? false)) {
      return;
    }
    setState(() {
      _busyDownloadCode = code;
      _error = '';
    });
    try {
      final res = await _repo.downloadModel(
        widget.serverAddress,
        language: code,
      );
      if (!mounted) return;
      setState(() {
        if (res.status != null) _status = res.status;
        if (!res.ok) {
          _busyDownloadCode = null;
          _error = res.error;
        }
      });
      unawaited(_refresh());
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busyDownloadCode = null;
        _error = 'Không tải được mô hình TinyASR: $e';
      });
    }
  }

  String _headerSubtitle() {
    if (_hybridRepo != null && _effectiveMode == AsrExecutionMode.local) {
      return 'Chuyển giọng nói thành văn bản cục bộ trên thiết bị (~35 MB, không gửi âm thanh qua mạng).';
    }
    return 'Chuyển giọng nói thành văn bản trên máy chủ Rust :8787 (không cần tải mô hình về thiết bị).';
  }

  String _modeLabel(AsrExecutionMode mode) =>
      mode == AsrExecutionMode.local ? 'Cục bộ' : 'Máy chủ';

  String _downloadStageLabel(AsrStatus status) {
    final stage = status.downloadStage.trim();
    if (stage.isNotEmpty && stage != 'starting') return stage;
    return _hybridRepo != null && _effectiveMode == AsrExecutionMode.local
        ? 'Đang tải mô hình TinyASR cục bộ…'
        : 'Đang tải mô hình TinyASR…';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = reduceMotionOf(context);
    final animDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 200);
    final hybrid = _hybridRepo;
    final status = _status;

    final Widget stateBody;
    if (_loading) {
      stateBody = Padding(
        key: const ValueKey('asr-state-loading'),
        padding: const EdgeInsets.symmetric(vertical: 28),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            ThrottledSpinner(size: 16, strokeWidth: 2, color: scheme.primary),
            const SizedBox(width: 10),
            Text(
              hybrid != null && _effectiveMode == AsrExecutionMode.local
                  ? 'Đang kiểm tra TinyASR cục bộ…'
                  : 'Đang kiểm tra trạng thái TinyASR…',
              style: textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    } else if (status == null) {
      stateBody = Container(
        key: ValueKey('asr-state-error-${_effectiveMode.name}'),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: scheme.errorContainer.withValues(alpha: 0.35),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: scheme.error.withValues(alpha: 0.35)),
        ),
        child: Row(
          children: [
            Icon(Icons.error_outline_rounded, color: scheme.error, size: 18),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                _error.isNotEmpty
                    ? _error
                    : 'Không kết nối được tới dịch vụ TinyASR.',
                style: textTheme.bodySmall?.copyWith(color: scheme.error),
              ),
            ),
          ],
        ),
      );
    } else {
      stateBody = Column(
        key: ValueKey('asr-state-ready-${_effectiveMode.name}'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildSummaryCard(context, status),
          if (_error.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: scheme.error.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: scheme.error.withValues(alpha: 0.30)),
              ),
              child: Text(
                _error,
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.error,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
          const SizedBox(height: 16),
          Text(
            hybrid != null
                ? 'Gói ngôn ngữ (${_modeLabel(_effectiveMode)})'
                : 'Gói ngôn ngữ',
            style: textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 8),
          if (status.models.isEmpty)
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: scheme.surfaceContainer,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: scheme.outlineVariant.withValues(alpha: 0.35),
                ),
              ),
              child: Text(
                'Chưa có danh sách gói ngôn ngữ TinyASR.',
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            )
          else
            for (final model in status.models)
              _buildModelRow(context, status, model),
        ],
      );
    }

    final stateSwitcher = AnimatedSwitcher(
      duration: animDuration,
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      transitionBuilder: (child, anim) =>
          reduceMotion ? child : FadeTransition(opacity: anim, child: child),
      child: stateBody,
    );

    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 28),
      children: [
        Row(
          children: [
            Icon(Icons.mic_none_rounded, color: scheme.primary, size: 22),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Nhận dạng giọng nói (TinyASR)',
                    style: textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  AnimatedSwitcher(
                    duration: animDuration,
                    transitionBuilder: (child, anim) => reduceMotion
                        ? child
                        : FadeTransition(opacity: anim, child: child),
                    child: Align(
                      key: ValueKey('asr-subtitle-${_effectiveMode.name}'),
                      alignment: Alignment.centerLeft,
                      child: Text(
                        _headerSubtitle(),
                        style: textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: 'Tải lại trạng thái',
              onPressed: _loading || _busyMode ? null : _refresh,
              icon: const Icon(Icons.refresh_rounded, size: 20),
            ),
          ],
        ),
        if (hybrid != null) ...[
          const SizedBox(height: 16),
          _buildModeCard(context, hybrid),
        ],
        const SizedBox(height: 16),
        if (reduceMotion)
          stateSwitcher
        else
          AnimatedSize(
            duration: animDuration,
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: stateSwitcher,
          ),
      ],
    );
  }

  Widget _buildModeCard(BuildContext context, HybridAsrRepository hybrid) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final highContrast = MediaQuery.highContrastOf(context);
    final reduceMotion = reduceMotionOf(context);
    final animDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 180);
    final currentMode = _effectiveMode;
    final localSupported = hybrid.isLocalSupported;

    final Widget descriptionChild;
    if (_busyMode && _pendingMode != null) {
      descriptionChild = Row(
        key: const ValueKey('asr-mode-busy'),
        children: [
          ThrottledSpinner(size: 13, strokeWidth: 2, color: scheme.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _pendingMode == AsrExecutionMode.local
                  ? 'Đang chuyển sang Cục bộ (thiết bị)…'
                  : 'Đang chuyển sang Máy chủ…',
              style: textTheme.bodySmall?.copyWith(
                color: scheme.primary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      );
    } else {
      descriptionChild = Align(
        key: ValueKey('asr-mode-desc-${currentMode.name}'),
        alignment: Alignment.centerLeft,
        child: Text(
          currentMode == AsrExecutionMode.local
              ? 'Chạy trực tiếp bằng TinyASR FFI trên máy này, độ trễ thấp, không gửi âm thanh qua mạng.'
              : 'Gửi luồng âm thanh tới Rust server :8787 xử lý (không cần tải mô hình về thiết bị).',
          style: textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      );
    }

    final descriptionSwitcher = AnimatedSwitcher(
      duration: animDuration,
      transitionBuilder: (child, anim) =>
          reduceMotion ? child : FadeTransition(opacity: anim, child: child),
      child: descriptionChild,
    );

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: highContrast
              ? scheme.outline
              : scheme.outlineVariant.withValues(alpha: 0.45),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.tune_rounded, size: 18, color: scheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Nơi xử lý giọng nói',
                  style: textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.all(4),
            decoration: BoxDecoration(
              color: scheme.surfaceContainer,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: highContrast
                    ? scheme.outline
                    : scheme.outlineVariant.withValues(alpha: 0.35),
              ),
            ),
            child: Row(
              children: [
                Expanded(
                  child: _buildModePill(
                    context,
                    pillKey: const Key('asr-mode-local'),
                    icon: Icons.memory_rounded,
                    label: 'Cục bộ (thiết bị)',
                    selected: currentMode == AsrExecutionMode.local,
                    enabled: localSupported && !_busyMode,
                    onTap: () => _selectMode(AsrExecutionMode.local),
                  ),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: _buildModePill(
                    context,
                    pillKey: const Key('asr-mode-server'),
                    icon: Icons.dns_rounded,
                    label: 'Máy chủ',
                    selected: currentMode == AsrExecutionMode.server,
                    enabled: !_busyMode,
                    onTap: () => _selectMode(AsrExecutionMode.server),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          if (reduceMotion)
            descriptionSwitcher
          else
            AnimatedSize(
              duration: animDuration,
              curve: Curves.easeOutCubic,
              alignment: Alignment.topLeft,
              child: descriptionSwitcher,
            ),
          if (!localSupported) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: highContrast
                    ? scheme.surfaceContainer
                    : context.status.warning.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: highContrast
                      ? context.status.warning
                      : context.status.warning.withValues(alpha: 0.35),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.info_outline_rounded,
                    size: 16,
                    color: context.status.warning,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Thiết bị/trình duyệt này chưa hỗ trợ thư viện native TinyASR — tự dùng Máy chủ.',
                      style: textTheme.bodySmall?.copyWith(
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildModePill(
    BuildContext context, {
    required Key pillKey,
    required IconData icon,
    required String label,
    required bool selected,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final highContrast = MediaQuery.highContrastOf(context);
    final reduceMotion = reduceMotionOf(context);
    final animDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 180);

    final Color bgColor;
    final Color borderColor;
    final Color fgColor;
    if (selected) {
      bgColor = highContrast
          ? scheme.primaryContainer
          : scheme.primaryContainer.withValues(alpha: 0.85);
      borderColor = highContrast
          ? scheme.primary
          : scheme.primary.withValues(alpha: 0.45);
      fgColor = scheme.onPrimaryContainer;
    } else {
      bgColor = scheme.surfaceContainer.withValues(alpha: 0);
      borderColor = scheme.outlineVariant.withValues(alpha: 0);
      fgColor = enabled
          ? scheme.onSurfaceVariant
          : scheme.onSurfaceVariant.withValues(alpha: 0.45);
    }

    return Semantics(
      button: true,
      selected: selected,
      enabled: enabled,
      child: Material(
        color: bgColor,
        borderRadius: BorderRadius.circular(9),
        child: InkWell(
          key: pillKey,
          borderRadius: BorderRadius.circular(9),
          onTap: enabled ? onTap : null,
          child: AnimatedContainer(
            duration: animDuration,
            curve: Curves.easeOutCubic,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(9),
              border: Border.all(
                color: borderColor,
                width: selected && highContrast ? 1.2 : 0.85,
              ),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 16, color: fgColor),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.labelMedium?.copyWith(
                      color: fgColor,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSummaryCard(BuildContext context, AsrStatus status) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final readyColor = status.ready ? context.status.success : context.status.warning;
    final sourceSuffix =
        _hybridRepo != null ? ' · ${_modeLabel(_effectiveMode)}' : '';

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                status.ready
                    ? Icons.check_circle_rounded
                    : status.downloading
                    ? Icons.downloading_rounded
                    : Icons.info_outline_rounded,
                color: status.downloading ? scheme.primary : readyColor,
                size: 20,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      status.ready
                          ? 'Sẵn sàng · ${status.languageLabel}$sourceSuffix'
                          : status.downloading
                          ? _downloadStageLabel(status)
                          : 'Chưa tải gói ${status.languageLabel}$sourceSuffix',
                      style: textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      status.vadInstalled
                          ? 'Silero VAD: đã cài · Tần số mẫu ${status.sampleRate} Hz'
                          : 'Silero VAD sẽ tự động tải kèm (~1.8 MB) khi cài gói đầu tiên.',
                      style: textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (!status.ready && !status.downloading)
                FilledButton.tonal(
                  onPressed: _busyMode || _busyDownloadCode != null
                      ? null
                      : () => _downloadModel(status.language),
                  child: const Text('Tải ngay'),
                ),
            ],
          ),
          if (status.downloading) ...[
            const SizedBox(height: 10),
            if (status.downloadProgress > 0.01 && status.downloadProgress < 1.0)
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: status.downloadProgress,
                  minHeight: 4,
                  color: scheme.primary,
                ),
              )
            else
              ThrottledLinearProgress(minHeight: 4, color: scheme.primary),
          ],
        ],
      ),
    );
  }

  Widget _buildModelRow(
    BuildContext context,
    AsrStatus status,
    AsrModelInfo model,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final selected = status.language == model.code;
    final downloadingThis =
        (status.downloading && status.downloadLanguage == model.code) ||
        _busyDownloadCode == model.code;

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: selected
            ? scheme.primary.withValues(alpha: 0.10)
            : scheme.surfaceContainer,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: selected
              ? scheme.primary.withValues(alpha: 0.50)
              : scheme.outlineVariant.withValues(alpha: 0.35),
        ),
      ),
      child: Row(
        children: [
          Icon(
            selected ? Icons.radio_button_checked : Icons.radio_button_off,
            size: 18,
            color: selected ? scheme.primary : scheme.onSurfaceVariant,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: selected || _busyLanguage || _busyMode
                  ? null
                  : () => _selectLanguage(model.code),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${model.label} (${model.code})',
                      style: textTheme.bodyMedium?.copyWith(
                        fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      ),
                    ),
                    Text(
                      model.installed
                          ? 'Đã cài đặt · ${model.sizeMb.toStringAsFixed(1)} MB'
                          : 'Chưa tải · ~${model.sizeMb.toStringAsFixed(1)} MB',
                      style: textTheme.bodySmall?.copyWith(
                        color: model.installed
                            ? context.status.success
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          if (downloadingThis)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                ThrottledSpinner(size: 14, strokeWidth: 2, color: scheme.primary),
                const SizedBox(width: 6),
                Text(
                  status.downloading && status.downloadProgress > 0
                      ? '${(status.downloadProgress * 100).round()}%'
                      : 'Đang tải…',
                  style: textTheme.labelSmall?.copyWith(color: scheme.primary),
                ),
              ],
            )
          else if (!model.installed)
            OutlinedButton(
              onPressed: _busyMode || status.downloading || _busyDownloadCode != null
                  ? null
                  : () => _downloadModel(model.code),
              style: OutlinedButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              ),
              child: const Text('Tải'),
            )
          else if (!selected)
            TextButton(
              onPressed: _busyLanguage || _busyMode
                  ? null
                  : () => _selectLanguage(model.code),
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              ),
              child: const Text('Chọn'),
            )
          else
            Text(
              'Đang dùng',
              style: textTheme.labelSmall?.copyWith(
                color: scheme.primary,
                fontWeight: FontWeight.w700,
              ),
            ),
        ],
      ),
    );
  }
}
