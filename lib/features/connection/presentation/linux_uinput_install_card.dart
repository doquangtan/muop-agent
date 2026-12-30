import 'dart:async';

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/chat/presentation/run_command_dialog.dart';

/// Lệnh bash cài đặt dự phòng khi chưa kết nối tới máy chủ để lấy đường dẫn cụ thể.
const String kLinuxUinputInstallFallbackCommand =
    'bash packaging/gnome-wake/install.sh';

/// Trạng thái dịch vụ uinput mở khóa màn hình từ `GET /api/screen/uinput-status`.
class LinuxUinputStatus {
  const LinuxUinputStatus({
    required this.supported,
    required this.state,
    this.socketPath = '',
    this.installCommand = '',
    this.detail = '',
  });

  final bool supported;

  /// `'ready'` | `'outdated'` | `'not_installed'` | `'unsupported'`
  final String state;
  final String socketPath;
  final String installCommand;
  final String detail;

  bool get isReady => state == 'ready';
  bool get isOutdated => state == 'outdated';

  factory LinuxUinputStatus.fromJson(Map<String, dynamic> json) =>
      LinuxUinputStatus(
        supported: json['supported'] == true,
        state: '${json['state'] ?? 'not_installed'}'.trim().toLowerCase(),
        socketPath: '${json['socketPath'] ?? ''}'.trim(),
        installCommand: '${json['installCommand'] ?? ''}'.trim(),
        detail: '${json['detail'] ?? ''}'.trim(),
      );
}

typedef LinuxUinputStatusFetcher =
    Future<LinuxUinputStatus> Function(String serverAddress);

typedef LinuxUinputCommandRunner =
    Future<void> Function(
      BuildContext context,
      String serverAddress,
      String command,
    );

Future<LinuxUinputStatus> fetchLinuxUinputStatus(String serverAddress) async {
  final (status, body) = await restRequest(
    serverAddress,
    'GET',
    '/api/screen/uinput-status',
    timeout: const Duration(seconds: 6),
  );
  if (status < 200 || status >= 300 || body['ok'] == false) {
    final err = '${body['error'] ?? ''}'.trim();
    throw StateError(
      err.isNotEmpty
          ? err
          : 'Không kiểm tra được trạng thái uinput (HTTP $status).',
    );
  }
  return LinuxUinputStatus.fromJson(body);
}

Future<void> _defaultRunUinputCommand(
  BuildContext context,
  String serverAddress,
  String command,
) => showRunCommandDialog(
  context,
  serverAddress: serverAddress,
  command: command,
);

/// Thẻ hiển thị lệnh bash cài dịch vụ uinput mở khóa màn hình dưới mục máy chủ Linux,
/// kèm nút "Chạy" (mở terminal máy local để người dùng tự nhập mật khẩu sudo) và nút "Sao chép".
///
/// Tuân thủ nguyên tắc UI/UX (mục 00):
/// - Bấm "Chạy" hoặc "Kiểm tra lại" hiện trạng thái bận ngay trong 1 khung hình và khóa nút chống bấm đúp.
/// - Trạng thái cài đặt chỉ đổi theo kết quả `GET /api/screen/uinput-status` thật từ máy chủ.
/// - Tự đối soát lại `GET /api/screen/uinput-status` sau khi đóng terminal chạy lệnh.
/// - Chuyển trạng thái tại chỗ bằng `AnimatedSwitcher`/`AnimatedSize`, tôn trọng `reduceMotionOf`.
class LinuxUinputInstallCard extends StatefulWidget {
  const LinuxUinputInstallCard({
    super.key,
    required this.serverAddress,
    required this.isConnected,
    this.hideWhenUnsupported = false,
    this.statusFetcher = fetchLinuxUinputStatus,
    this.onRunCommand = _defaultRunUinputCommand,
  });

  final String serverAddress;
  final bool isConnected;

  /// Khi `true` (ví dụ node Proxy chưa biết rõ OS), ẩn card nếu server không phải Linux hoặc chưa tải được.
  final bool hideWhenUnsupported;
  final LinuxUinputStatusFetcher statusFetcher;
  final LinuxUinputCommandRunner onRunCommand;

  @override
  State<LinuxUinputInstallCard> createState() => _LinuxUinputInstallCardState();
}

class _LinuxUinputInstallCardState extends State<LinuxUinputInstallCard> {
  LinuxUinputStatus? _status;
  bool _loading = false;
  bool _running = false;
  String? _loadError;
  String? _actionError;
  bool _copied = false;
  Timer? _copiedResetTimer;
  int _epoch = 0;

  @override
  void initState() {
    super.initState();
    if (widget.isConnected) {
      unawaited(_load());
    }
  }

  @override
  void didUpdateWidget(covariant LinuxUinputInstallCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.serverAddress != widget.serverAddress) {
      _status = null;
      _loadError = null;
      _actionError = null;
      if (widget.isConnected) {
        unawaited(_load());
      } else {
        setState(() => _loading = false);
      }
    } else if (!oldWidget.isConnected && widget.isConnected) {
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    _copiedResetTimer?.cancel();
    super.dispose();
  }

  String get _effectiveCommand {
    final cmd = _status?.installCommand.trim() ?? '';
    return cmd.isNotEmpty ? cmd : kLinuxUinputInstallFallbackCommand;
  }

  Future<void> _load() async {
    if (!widget.isConnected) return;
    final epoch = ++_epoch;
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final result = await widget.statusFetcher(widget.serverAddress);
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _status = result;
        _loadError = null;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      final msg = e is StateError ? e.message.trim() : '$e';
      setState(() {
        _loadError = msg.isNotEmpty
            ? msg
            : 'Không kiểm tra được trạng thái dịch vụ uinput.';
        _loading = false;
      });
    }
  }

  Future<void> _handleCopy() async {
    await Clipboard.setData(ClipboardData(text: _effectiveCommand));
    if (!mounted) return;
    _copiedResetTimer?.cancel();
    setState(() => _copied = true);
    _copiedResetTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  Future<void> _handleRun() async {
    if (_running || !widget.isConnected) return;
    // Quy tắc 00.1 & 00.6: phản hồi ngay trong 1 khung hình và khóa nút chống bấm đúp
    setState(() {
      _running = true;
      _actionError = null;
    });
    try {
      await widget.onRunCommand(
        context,
        widget.serverAddress,
        _effectiveCommand,
      );
    } catch (e) {
      if (mounted) {
        final msg = e is StateError ? e.message.trim() : '$e';
        setState(() {
          _actionError = msg.isNotEmpty
              ? msg
              : 'Không mở được terminal để chạy lệnh cài đặt.';
        });
      }
    } finally {
      if (mounted) {
        setState(() => _running = false);
        // Quy tắc 00.4: đối soát trạng thái thật từ máy chủ sau khi terminal đóng
        await _load();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final status = _status;
    if (status != null && !status.supported) {
      return const SizedBox.shrink();
    }
    if (widget.hideWhenUnsupported && (status == null || !widget.isConnected)) {
      return const SizedBox.shrink();
    }

    final scheme = context.scheme;
    final statusColors = context.status;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = reduceMotionOf(context);
    final animDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 180);

    final Color accent;
    final String pillLabel;
    final String description;
    if (!widget.isConnected) {
      accent = scheme.onSurfaceVariant;
      pillLabel = 'Chưa kết nối';
      description =
          'Kết nối tới máy chủ Linux này để kiểm tra trạng thái hoặc bấm Chạy cài dịch vụ uinput (mở terminal và tự nhập mật khẩu sudo).';
    } else if (_loading && status == null) {
      accent = scheme.primary;
      pillLabel = 'Đang kiểm tra…';
      description =
          'Đang kiểm tra dịch vụ uinput mở khóa màn hình trên máy chủ Linux…';
    } else if (status != null && status.isReady) {
      accent = statusColors.success;
      pillLabel = 'Đã cài';
      description =
          'Dịch vụ uinput mở khóa màn hình đã sẵn sàng. Có thể chạy lại nếu vừa cập nhật máy chủ.';
    } else if (status != null && status.isOutdated) {
      accent = statusColors.warning;
      pillLabel = 'Cần cập nhật';
      description =
          'Đang chạy helper bản cũ (chỉ đánh thức). Bấm Chạy để mở terminal trên máy chủ và tự nhập mật khẩu sudo cập nhật.';
    } else {
      accent = statusColors.warning;
      pillLabel = status == null ? 'Chưa rõ' : 'Chưa cài';
      description =
          'Cài dịch vụ uinput trên máy Linux để mở khóa màn hình từ xa không cần Portal. Bấm Chạy để mở terminal và tự nhập mật khẩu sudo.';
    }

    final isReady = widget.isConnected && status != null && status.isReady;
    final borderColor = !widget.isConnected
        ? scheme.outlineVariant
        : accent.withValues(alpha: 0.45);
    final canRun = widget.isConnected && !_running && !_loading;

    final card = Container(
      key: const Key('linux-uinput-install-card'),
      width: double.infinity,
      padding: EdgeInsets.symmetric(
        horizontal: 10,
        vertical: isReady ? 8 : 10,
      ),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: borderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(
                isReady
                    ? Icons.check_circle_outline_rounded
                    : Icons.keyboard_alt_outlined,
                size: 15,
                color: accent,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Mở khóa màn hình Linux (uinput)',
                  style: textTheme.labelMedium?.copyWith(
                    color: accent,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              AnimatedSwitcher(
                duration: animDuration,
                child: Container(
                  key: ValueKey('uinput-pill-$pillLabel'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: accent.withValues(alpha: 0.45)),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_loading && status == null) ...[
                        ThrottledSpinner(
                          size: 10,
                          strokeWidth: 1.6,
                          color: accent,
                        ),
                        const SizedBox(width: 5),
                      ],
                      Text(
                        pillLabel,
                        style: textTheme.labelSmall?.copyWith(
                          color: accent,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (widget.isConnected)
                IconButton(
                  key: const Key('linux-uinput-refresh-btn'),
                  tooltip: 'Kiểm tra lại trạng thái uinput',
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.all(4),
                  constraints: const BoxConstraints(
                    minWidth: 28,
                    minHeight: 28,
                  ),
                  onPressed: (_loading || _running)
                      ? null
                      : () => unawaited(_load()),
                  icon: _loading && status != null
                      ? const ThrottledSpinner(size: 13, strokeWidth: 1.8)
                      : Icon(
                          Icons.refresh_rounded,
                          size: 16,
                          color: scheme.onSurfaceVariant,
                        ),
                ),
            ],
          ),
          if (!isReady) ...[
            const SizedBox(height: 6),
            Text(
              description,
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
          AnimatedSwitcher(
            duration: animDuration,
            child: (_loadError ?? _actionError) == null
                ? const SizedBox.shrink(key: ValueKey('uinput-err-empty'))
                : Padding(
                    key: ValueKey('uinput-err-${_loadError ?? _actionError}'),
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      (_actionError ?? _loadError)!,
                      key: const Key('linux-uinput-error'),
                      style: textTheme.bodySmall?.copyWith(color: scheme.error),
                    ),
                  ),
          ),
          if (!isReady) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              decoration: BoxDecoration(
                color: scheme.surfaceContainer,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: scheme.outlineVariant),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SelectableText(
                    _effectiveCommand,
                    key: const Key('linux-uinput-command-text'),
                    style: textTheme.bodySmall?.copyWith(
                      fontFamily: 'monospace',
                      fontSize: 11.5,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    alignment: WrapAlignment.end,
                    children: [
                      TextButton.icon(
                        key: const Key('linux-uinput-copy-btn'),
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                        ),
                        onPressed: _handleCopy,
                        icon: Icon(
                          _copied ? Icons.check_rounded : Icons.copy_rounded,
                          size: 14,
                        ),
                        label: Text(
                          _copied ? 'Đã chép' : 'Sao chép',
                          style: textTheme.labelSmall,
                        ),
                      ),
                      FilledButton.tonalIcon(
                        key: const Key('linux-uinput-run-btn'),
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 4,
                          ),
                        ),
                        onPressed: canRun
                            ? () => unawaited(_handleRun())
                            : null,
                        icon: _running
                            ? const ThrottledSpinner(size: 13, strokeWidth: 1.8)
                            : const Icon(Icons.play_arrow_rounded, size: 16),
                        label: Text(
                          _running ? 'Đang mở terminal…' : 'Chạy',
                          style: textTheme.labelSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );

    if (reduceMotion) return card;

    return AnimatedSize(
      duration: animDuration,
      curve: Curves.easeOutCubic,
      alignment: Alignment.topLeft,
      child: card,
    );
  }
}
