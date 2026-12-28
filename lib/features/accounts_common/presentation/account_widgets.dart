import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/chat/presentation/quota_detail_sheet.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Thẻ trạng thái tài khoản dùng chung cho agy và Claude Code CLI (cùng một widget, cùng bố cục).
/// [description] là dòng mô tả dưới email; [badge] là nhãn gói (ví dụ "PRO"), rỗng thì không hiện.
/// [quota] chỉ được hiển thị bên trong thẻ khi [loggedIn] là true.
class AccountStatusCard extends StatelessWidget {
  const AccountStatusCard({
    super.key,
    required this.loggedIn,
    required this.description,
    this.email = '',
    this.badge = '',
    this.quota,
    this.onRefreshQuota,
  });

  final bool loggedIn;
  final String description;
  final String email;
  final String badge;

  /// Báo cáo quota của tài khoản; chỉ hiển thị khi đã đăng nhập.
  final QuotaReport? quota;

  /// Làm mới quota của tài khoản khi bấm nút làm mới trong thẻ.
  final VoidCallback? onRefreshQuota;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final textTheme = Theme.of(context).textTheme;
    final color = loggedIn ? status.success : status.warning;
    final showQuota = loggedIn && quota != null;
    final animDuration = reduceMotionOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 220);

    return Material(
      color: scheme.surfaceContainerLow,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Icon(
                    loggedIn
                        ? Icons.verified_user_rounded
                        : Icons.lock_open_rounded,
                    color: color,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            loggedIn ? 'Đã đăng nhập' : 'Chưa đăng nhập',
                            style: textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w700,
                              color: color,
                            ),
                          ),
                          if (loggedIn && badge.isNotEmpty)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: scheme.primaryContainer,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                badge.toUpperCase(),
                                style: textTheme.labelSmall?.copyWith(
                                  fontWeight: FontWeight.w700,
                                  color: scheme.onPrimaryContainer,
                                ),
                              ),
                            ),
                        ],
                      ),
                      if (loggedIn && email.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          email,
                          style: textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurface,
                          ),
                        ),
                      ],
                      const SizedBox(height: 4),
                      Text(
                        description,
                        style: textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            AnimatedSize(
              duration: animDuration,
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              child: AnimatedSwitcher(
                duration: animDuration,
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                child: showQuota
                    ? AccountQuotaBlock(
                        key: ValueKey(
                          'quota-${quota!.provider}-${quota!.loading}-${quota!.hasData}',
                        ),
                        report: quota!,
                        onRefresh: onRefreshQuota,
                      )
                    : const SizedBox.shrink(key: ValueKey('quota-hidden')),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Khối hiển thị quota bên trong thẻ tài khoản đã đăng nhập.
class AccountQuotaBlock extends StatelessWidget {
  const AccountQuotaBlock({super.key, required this.report, this.onRefresh});

  final QuotaReport report;
  final VoidCallback? onRefresh;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final groups = report.groups
        .where((g) => g.buckets.isNotEmpty)
        .toList(growable: false);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 12, bottom: 10),
          child: Divider(
            height: 1,
            thickness: 0.8,
            color: scheme.outlineVariant.withAlpha(140),
          ),
        ),
        Row(
          children: [
            Icon(Icons.speed_rounded, size: 15, color: scheme.onSurfaceVariant),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                'Quota tài khoản',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textTheme.labelMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
            const SizedBox(width: 6),
            if (report.loading) ...[
              const ThrottledSpinner(size: 12, strokeWidth: 1.6),
              const SizedBox(width: 6),
              Text(
                'Đang tải…',
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ] else if (onRefresh != null)
              Tooltip(
                message: 'Làm mới quota',
                child: InkWell(
                  key: Key('refresh-quota-${report.provider}'),
                  borderRadius: BorderRadius.circular(8),
                  onTap: onRefresh,
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Icon(
                      Icons.refresh_rounded,
                      size: 16,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 8),
        if (report.loading && groups.isEmpty)
          Text(
            'Đang tải dữ liệu quota…',
            style: textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          )
        else if (groups.isEmpty)
          Text(
            report.needsVerification
                ? 'Tài khoản cần xác minh để xem dữ liệu quota.'
                : (report.error.isEmpty
                      ? 'Không có dữ liệu quota'
                      : 'Không có dữ liệu quota: ${report.error}'),
            style: textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          )
        else
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < groups.length; i++) ...[
                if (i > 0) const SizedBox(height: 8),
                _AccountQuotaGroupCard(group: groups[i]),
              ],
            ],
          ),
      ],
    );
  }
}

class _AccountQuotaGroupCard extends StatelessWidget {
  const _AccountQuotaGroupCard({required this.group});

  final ModelQuotaGroup group;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
        color: scheme.surfaceContainer,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: scheme.outlineVariant.withAlpha(150)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            group.displayName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: textTheme.labelMedium?.copyWith(
              fontWeight: FontWeight.w800,
              color: scheme.primary,
            ),
          ),
          const SizedBox(height: 6),
          for (var i = 0; i < group.buckets.length; i++) ...[
            if (i > 0) const SizedBox(height: 8),
            _AccountQuotaBucketRow(bucket: group.buckets[i]),
          ],
        ],
      ),
    );
  }
}

class _AccountQuotaBucketRow extends StatelessWidget {
  const _AccountQuotaBucketRow({required this.bucket});

  final ModelQuotaBucket bucket;

  String get _label => bucket.window == '5h'
      ? 'Limit giờ (5h)'
      : 'Limit tuần (${bucket.displayName})';

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final color = quotaStatusColor(context, bucket.remainingPercent);
    final resetText = formatQuotaReset(bucket.resetTime);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                _label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textTheme.labelSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: scheme.onSurface,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '${bucket.remainingPercent.round()}%',
              style: textTheme.labelSmall?.copyWith(
                fontFamily: 'monospace',
                fontWeight: FontWeight.w800,
                color: color,
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(
            minHeight: 4,
            value: bucket.remainingFraction.clamp(0.0, 1.0),
            backgroundColor: scheme.surfaceContainerHighest,
            valueColor: AlwaysStoppedAnimation<Color>(color),
          ),
        ),
        if (resetText != null) ...[
          const SizedBox(height: 3),
          Text(
            resetText,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: textTheme.labelSmall?.copyWith(
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
  }
}

/// Nút đăng xuất dùng chung (nút viền, màu lỗi); đang bận thì hiện vòng quay và khóa nút
class AccountLogoutButton extends StatelessWidget {
  const AccountLogoutButton({
    super.key,
    required this.busy,
    required this.onLogout,
  });

  final bool busy;
  final VoidCallback onLogout;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Align(
      alignment: Alignment.centerLeft,
      child: OutlinedButton.icon(
        style: OutlinedButton.styleFrom(foregroundColor: scheme.error),
        onPressed: busy ? null : onLogout,
        icon: busy
            ? const ThrottledSpinner(size: 16, strokeWidth: 2)
            : const Icon(Icons.logout_rounded),
        label: const Text('Đăng xuất'),
      ),
    );
  }
}

/// Panel dùng chung cho tài khoản chính và sandbox. Claude nhận mã,
/// Codex chờ callback từ trình duyệt trên máy chạy CLI.
class AccountLoginPanel extends StatefulWidget {
  const AccountLoginPanel({
    super.key,
    required this.id,
    required this.url,
    required this.busy,
    required this.onCancel,
    this.busyLabel,
    this.codeController,
    this.onSubmit,
  }) : assert((codeController == null) == (onSubmit == null));

  final String id;
  final String url;
  final bool busy;
  final String? busyLabel;
  final VoidCallback onCancel;
  final TextEditingController? codeController;
  final VoidCallback? onSubmit;

  @override
  State<AccountLoginPanel> createState() => _AccountLoginPanelState();
}

class _AccountLoginPanelState extends State<AccountLoginPanel> {
  String? _linkBusy;
  String? _error;

  Future<void> _useLink({required bool copy}) async {
    if (widget.busy || _linkBusy != null) return;
    setState(() {
      _linkBusy = copy ? 'Đang sao chép…' : 'Đang mở link…';
      _error = null;
    });
    const timeout = Duration(seconds: 10);
    try {
      if (copy) {
        await Clipboard.setData(ClipboardData(text: widget.url))
            .timeout(timeout);
        if (mounted) {
          ScaffoldMessenger.maybeOf(context)
              ?.showSnackBar(const SnackBar(content: Text('Đã sao chép link')));
        }
      } else {
        final uri = Uri.parse(widget.url);
        if (!['http', 'https'].contains(uri.scheme) ||
            !await launchUrl(
              uri,
              mode: LaunchMode.externalApplication,
            ).timeout(timeout)) {
          throw StateError('Không mở được link');
        }
      }
    } catch (_) {
      _error = copy
          ? 'Không sao chép được link. Hãy chọn và sao chép thủ công.'
          : 'Không mở được trình duyệt. Hãy sao chép link rồi mở thủ công.';
    } finally {
      if (mounted) setState(() => _linkBusy = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final style = Theme.of(context).textTheme.bodySmall;
    final code = widget.codeController != null;
    final disabled = widget.busy || _linkBusy != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          code
              ? '1. Mở link và đăng nhập tài khoản Anthropic (Claude) của bạn.\n'
                    '2. Sao chép mã xác thực hoặc URL trang callback và dán bên dưới.\n'
                    '3. Mã hết hạn sau ít phút, vui lòng gửi sớm.'
              : 'Đang chờ đăng nhập trên trình duyệt. Mở link trên máy chạy Codex và đăng nhập ChatGPT. Trạng thái sẽ tự cập nhật.',
          style: style?.copyWith(color: scheme.onSurfaceVariant),
        ),
        const SizedBox(height: 10),
        Material(
          color: scheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(12),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (widget.url.isEmpty)
                  const Text('Đang chờ link đăng nhập từ máy chủ…')
                else ...[
                  SelectableText(
                    widget.url,
                    maxLines: 3,
                    style: style?.copyWith(fontFamily: 'monospace'),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.tonalIcon(
                        key: Key('${widget.id}-open-link'),
                        onPressed: disabled
                            ? null
                            : () => _useLink(copy: false),
                        icon: const Icon(Icons.open_in_new_rounded, size: 18),
                        label: const Text('Mở link'),
                      ),
                      OutlinedButton.icon(
                        key: Key('${widget.id}-copy-link'),
                        onPressed: disabled ? null : () => _useLink(copy: true),
                        icon: const Icon(Icons.copy_rounded, size: 18),
                        label: const Text('Sao chép'),
                      ),
                    ],
                  ),
                  if (_linkBusy != null) Text(_linkBusy!),
                  if (_error != null)
                    Text(_error!, style: style?.copyWith(color: scheme.error)),
                ],
              ],
            ),
          ),
        ),
        if (code) ...[
          const SizedBox(height: 12),
          TextField(
            controller: widget.codeController,
            enabled: !widget.busy,
            minLines: 1,
            maxLines: 3,
            style: style?.copyWith(fontFamily: 'monospace'),
            decoration: const InputDecoration(
              labelText: 'Mã xác thực hoặc URL trang callback',
              isDense: true,
            ),
            onSubmitted: widget.busy ? null : (_) => widget.onSubmit!(),
          ),
        ],
        const SizedBox(height: 10),
        Wrap(
          alignment: WrapAlignment.end,
          spacing: 8,
          runSpacing: 6,
          children: [
            TextButton(
              key: Key('${widget.id}-cancel-login'),
              onPressed: widget.busy ? null : widget.onCancel,
              child: Text(widget.busyLabel ?? 'Hủy đăng nhập'),
            ),
            if (code)
              FilledButton(
                onPressed: widget.busy ? null : widget.onSubmit,
                child: widget.busy
                    ? const ThrottledSpinner(size: 16, strokeWidth: 2)
                    : const Text('Gửi mã'),
              ),
          ],
        ),
      ],
    );
  }
}
