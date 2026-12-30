import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_linear_progress.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/asr/domain/asr_entities.dart';
import 'package:muop_agent/features/asr/domain/asr_repository.dart';

/// Mục Cài đặt cho mô hình nhận dạng giọng nói TinyASR:
/// chọn ngôn ngữ mặc định, tải gói mô hình từ HuggingFace và xem trạng thái sẵn sàng.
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

  AsrStatus? _status;
  bool _loading = true;
  bool _busyLanguage = false;
  String? _busyDownloadCode;
  String _error = '';
  StreamSubscription<AsrStatus>? _statusSub;

  @override
  void initState() {
    super.initState();
    _statusSub = _repo.statusStream.listen((st) {
      if (!mounted) return;
      setState(() {
        _status = st;
        _loading = false;
        if (!st.downloading) _busyDownloadCode = null;
        if (st.error.isNotEmpty) _error = st.error;
      });
    });
    unawaited(_refresh());
  }

  @override
  void didUpdateWidget(covariant AsrSettingsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.serverAddress != widget.serverAddress) {
      unawaited(_refresh());
    }
  }

  @override
  void dispose() {
    unawaited(_statusSub?.cancel());
    super.dispose();
  }

  Future<void> _refresh() async {
    setState(() {
      _loading = _status == null;
      _error = '';
    });
    final fetched = await _repo.fetchStatus(widget.serverAddress);
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (fetched != null) {
        _status = fetched;
        _error = fetched.error;
      } else {
        _error = 'Không tải được trạng thái TinyASR từ máy chủ.';
      }
    });
  }

  Future<void> _selectLanguage(String code) async {
    if (_busyLanguage) return;
    setState(() {
      _busyLanguage = true;
      _error = '';
    });
    final res = await _repo.setLanguage(widget.serverAddress, code);
    if (!mounted) return;
    setState(() {
      _busyLanguage = false;
      if (res.status != null) _status = res.status;
      if (!res.ok && res.error.isNotEmpty) _error = res.error;
    });
    unawaited(_refresh());
  }

  Future<void> _downloadModel(String code) async {
    if (_busyDownloadCode != null || (_status?.downloading ?? false)) return;
    setState(() {
      _busyDownloadCode = code;
      _error = '';
    });
    final res = await _repo.downloadModel(widget.serverAddress, language: code);
    if (!mounted) return;
    setState(() {
      if (res.status != null) _status = res.status;
      if (!res.ok) {
        _busyDownloadCode = null;
        _error = res.error;
      }
    });
    unawaited(_refresh());
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final status = _status;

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
                  Text(
                    'Chuyển giọng nói thành văn bản cục bộ trên máy chủ (~35 MB, không gửi dữ liệu ra ngoài).',
                    style: textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: 'Tải lại trạng thái',
              onPressed: _loading ? null : _refresh,
              icon: const Icon(Icons.refresh_rounded, size: 20),
            ),
          ],
        ),
        const SizedBox(height: 16),
        if (_loading)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 28),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                ThrottledSpinner(size: 16, strokeWidth: 2, color: scheme.primary),
                const SizedBox(width: 10),
                Text(
                  'Đang kiểm tra trạng thái TinyASR…',
                  style: textTheme.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          )
        else if (status == null)
          Container(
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
          )
        else ...[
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
            'Gói ngôn ngữ',
            style: textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 8),
          for (final model in status.models)
            _buildModelRow(context, status, model),
        ],
      ],
    );
  }

  Widget _buildSummaryCard(BuildContext context, AsrStatus status) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final readyColor = status.ready ? context.status.success : context.status.warning;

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
                          ? 'Sẵn sàng · ${status.languageLabel}'
                          : status.downloading
                          ? (status.downloadStage.isNotEmpty
                              ? status.downloadStage
                              : 'Đang tải mô hình TinyASR…')
                          : 'Chưa tải gói ${status.languageLabel}',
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
                  onPressed: _busyDownloadCode != null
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
              onTap: selected || _busyLanguage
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
              onPressed: status.downloading || _busyDownloadCode != null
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
              onPressed: _busyLanguage ? null : () => _selectLanguage(model.code),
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
