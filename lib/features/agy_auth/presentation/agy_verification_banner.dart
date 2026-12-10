import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/agy_auth/data/agy_verification_api.dart';

/// Thẻ cảnh báo khi Antigravity (`agy`) gặp lỗi `Verification Required` (`VALIDATION_REQUIRED`).
/// Cung cấp nút mở URL xác minh Google trong trình duyệt, sao chép link, và kiểm tra lại sau khi xác minh.
class AgyVerificationBanner extends StatefulWidget {
  const AgyVerificationBanner({
    super.key,
    required this.url,
    this.message = '',
    this.compact = false,
    this.onRecheck,
    this.urlLauncher,
  });

  /// Đường dẫn xác minh Google (có thể rỗng nếu chưa trích được URL)
  final String url;

  /// Thông điệp chi tiết từ máy chủ / Google
  final String message;

  /// Bố cục gọn khi nhúng trong sheet quota hoặc thẻ lỗi stream
  final bool compact;

  /// Gọi máy chủ kiểm tra lại sau khi người dùng đã xác minh trên trình duyệt
  final Future<AgyVerificationRecheckResult> Function()? onRecheck;

  /// Cho phép giả lập `launchUrl` trong widget test
  final Future<bool> Function(Uri uri)? urlLauncher;

  @override
  State<AgyVerificationBanner> createState() => _AgyVerificationBannerState();
}

class _AgyVerificationBannerState extends State<AgyVerificationBanner> {
  bool _checking = false;
  String? _overrideUrl;
  String? _feedback;
  bool _feedbackIsError = false;

  String get _effectiveUrl {
    final override = _overrideUrl?.trim() ?? '';
    if (override.isNotEmpty) return override;
    return widget.url.trim();
  }

  @override
  void didUpdateWidget(covariant AgyVerificationBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url && widget.url.trim().isNotEmpty) {
      _overrideUrl = null;
    }
  }

  Future<void> _openUrl() async {
    final raw = _effectiveUrl;
    final uri = Uri.tryParse(raw);
    final launcher =
        widget.urlLauncher ??
        ((Uri u) => launchUrl(u, mode: LaunchMode.externalApplication));
    bool opened = false;
    if (uri != null && (uri.scheme == 'https' || uri.scheme == 'http')) {
      try {
        opened = await launcher(uri);
      } catch (_) {
        opened = false;
      }
    }
    if (!opened && mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(
          content: Text(
            'Không mở được trình duyệt. Hãy sao chép link rồi mở thủ công để xác minh.',
          ),
        ),
      );
    }
  }

  Future<void> _copyUrl() async {
    final raw = _effectiveUrl;
    if (raw.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: raw));
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(content: Text('Đã sao chép link xác minh')),
    );
  }

  Future<void> _recheck() async {
    final recheck = widget.onRecheck;
    if (recheck == null || _checking) return;
    setState(() {
      _checking = true;
      _feedback = null;
      _feedbackIsError = false;
    });
    try {
      final res = await recheck();
      if (!mounted) return;
      if (res.ok && res.verified) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(
            content: Text('Tài khoản Antigravity đã được xác minh.'),
          ),
        );
      } else if (res.ok && !res.verified) {
        setState(() {
          if (res.verificationUrl.trim().isNotEmpty) {
            _overrideUrl = res.verificationUrl.trim();
          }
          _feedback =
              'Tài khoản vẫn cần xác minh. Hãy hoàn tất xác minh trên trình duyệt rồi kiểm tra lại.';
          _feedbackIsError = true;
        });
      } else {
        setState(() {
          _feedback = res.error.isNotEmpty
              ? res.error
              : 'Không kiểm tra được trạng thái xác minh.';
          _feedbackIsError = true;
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _feedback = 'Không kiểm tra được trạng thái xác minh: $e';
        _feedbackIsError = true;
      });
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final warning = context.status.warning;
    final reduceMotion = reduceMotionOf(context);
    final animDuration =
        reduceMotion ? Duration.zero : const Duration(milliseconds: 200);
    final url = _effectiveUrl;
    final hasUrl = url.isNotEmpty;

    final subtitle = hasUrl
        ? 'Google yêu cầu xác minh tài khoản để tiếp tục dùng agy. Mở link bên dưới để xác minh trên trình duyệt.'
        : (widget.message.trim().isNotEmpty
            ? widget.message.trim()
            : 'Google yêu cầu xác minh tài khoản nhưng chưa lấy được link. Bấm Kiểm tra lại để tải link.');

    return Material(
      key: const Key('agy-verification-banner'),
      color: scheme.surfaceContainerHighest.withAlpha(228),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: warning.withAlpha(160), width: 0.95),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          widget.compact ? 10 : 14,
          widget.compact ? 8 : 10,
          widget.compact ? 10 : 12,
          widget.compact ? 8 : 10,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Icon(
                    Icons.verified_user_outlined,
                    size: 18,
                    color: warning,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Cần xác minh tài khoản agy (Verification Required)',
                        style: textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: scheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        style: textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (_feedback != null && _feedback!.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                _feedback!,
                key: const Key('agy-verification-feedback'),
                style: textTheme.bodySmall?.copyWith(
                  color: _feedbackIsError
                      ? scheme.error
                      : scheme.onSurfaceVariant,
                ),
              ),
            ],
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                if (hasUrl) ...[
                  FilledButton.icon(
                    key: const Key('agy-verification-open-url'),
                    onPressed: _openUrl,
                    icon: const Icon(Icons.open_in_new_rounded, size: 16),
                    label: const Text('Mở link xác minh'),
                  ),
                  OutlinedButton.icon(
                    key: const Key('agy-verification-copy-url'),
                    onPressed: _copyUrl,
                    icon: const Icon(Icons.copy_rounded, size: 16),
                    label: const Text('Sao chép link'),
                  ),
                ],
                if (widget.onRecheck != null)
                  OutlinedButton(
                    key: const Key('agy-verification-recheck'),
                    onPressed: _checking ? null : _recheck,
                    child: AnimatedSwitcher(
                      duration: animDuration,
                      child: _checking
                          ? const Row(
                              key: ValueKey('checking'),
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                ThrottledSpinner(size: 14, strokeWidth: 2),
                                SizedBox(width: 6),
                                Text('Đang kiểm tra…'),
                              ],
                            )
                          : Text(
                              hasUrl
                                  ? 'Đã xác minh · Kiểm tra lại'
                                  : 'Kiểm tra lấy link',
                              key: const ValueKey('idle'),
                            ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
