import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/desktop/domain/desktop_entities.dart';
import 'package:muop_agent/features/desktop/domain/desktop_repository.dart';

/// Card "Điều khiển Desktop & Chính sách chuột" trong tab Máy chủ.
///
/// Cho phép xem trạng thái phiên desktop (Wayland/X11), số lần chiếm chuột 10 phút qua,
/// bật trợ năng AT-SPI khi đang tắt, và chọn chính sách chuột (`allow` hoặc `deny`).
///
/// Tuân thủ 10 nguyên tắc mục 00:
/// - Phản hồi bận ngay trong 1 khung hình (khóa chọn, chống bấm đúp).
/// - Không cập nhật lạc quan; chỉ đổi dữ liệu sau khi máy chủ xác nhận + đối soát GET.
/// - Chuyển trạng thái tại chỗ có animation, tôn trọng `reduceMotionOf`.
/// - Lỗi/timeout luôn tắt trạng thái bận, hiện thông báo tiếng Việt và đối soát lại.
class DesktopPolicySection extends StatefulWidget {
  const DesktopPolicySection({
    super.key,
    required this.serverAddress,
    this.repository,
  });

  final String serverAddress;
  final DesktopRepository? repository;

  @override
  State<DesktopPolicySection> createState() => _DesktopPolicySectionState();
}

class _PolicyOptionSpec {
  const _PolicyOptionSpec({
    required this.policy,
    required this.title,
    required this.description,
    required this.icon,
  });

  final PointerPolicy policy;
  final String title;
  final String description;
  final IconData icon;
}

const _policyOptions = <_PolicyOptionSpec>[
  _PolicyOptionSpec(
    policy: PointerPolicy.allow,
    title: 'Cho phép dùng chuột',
    description: 'Cho phép AI Agent và điều khiển từ xa dùng chuột ngay mà không hỏi xác nhận (vẫn ghi sổ theo dõi).',
    icon: Icons.mouse_rounded,
  ),
  _PolicyOptionSpec(
    policy: PointerPolicy.deny,
    title: 'Không cho dùng chuột',
    description: 'Chặn hoàn toàn thao tác chuột; chỉ dùng điều khiển không chiếm chuột (desk_*) và bàn phím.',
    icon: Icons.block_rounded,
  ),
];

class _DesktopPolicySectionState extends State<DesktopPolicySection> {
  DesktopStatus? _status;
  PointerPolicy? _policy;
  int? _pointerEventsLast10Min;
  bool _loading = true;
  bool _unsupported = false;

  /// Lỗi khi tải / đối soát trạng thái từ máy chủ.
  String? _loadError;

  /// Lỗi của thao tác vừa bấm (lưu chính sách / bật trợ năng). Không bị xóa bởi đối soát ngay sau đó.
  String? _actionError;

  /// Chính sách đang chờ máy chủ xác nhận lưu (khác null => đang bận).
  PointerPolicy? _savingPolicy;

  /// Đang gửi yêu cầu bật trợ năng AT-SPI.
  bool _enablingA11y = false;

  /// Tăng mỗi khi đổi máy chủ hoặc tải lại để bỏ qua phản hồi cũ đến trễ.
  int _epoch = 0;

  StreamSubscription<DesktopPolicyEvent>? _policySub;

  DesktopRepository get _repo => widget.repository ?? AppDependencies.desktop;
  bool get _busy => _savingPolicy != null || _enablingA11y;
  PointerPolicy get _effectivePolicy =>
      _policy ?? _status?.pointerPolicy ?? PointerPolicy.allow;
  int get _pointerEventsCount =>
      _pointerEventsLast10Min ?? _status?.pointerEventsLast10Min ?? 0;

  @override
  void initState() {
    super.initState();
    _subscribePolicyEvents();
    _load();
  }

  @override
  void didUpdateWidget(covariant DesktopPolicySection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.repository != widget.repository) {
      _subscribePolicyEvents();
    }
    if (oldWidget.serverAddress != widget.serverAddress) {
      _status = null;
      _policy = null;
      _pointerEventsLast10Min = null;
      _unsupported = false;
      _loadError = null;
      _actionError = null;
      _savingPolicy = null;
      _enablingA11y = false;
      _load();
    }
  }

  @override
  void dispose() {
    _policySub?.cancel();
    super.dispose();
  }

  void _subscribePolicyEvents() {
    _policySub?.cancel();
    _policySub = _repo.policyEvents.listen((event) {
      if (!mounted || _busy || _unsupported) return;
      setState(() {
        _policy = event.policy;
        _pointerEventsLast10Min = event.pointerEventsLast10Min;
      });
    });
  }

  bool _isUnsupportedStatus(DesktopStatus status) {
    if (status.ok && !status.supported) return true;
    if (!status.ok &&
        !status.supported &&
        status.error.toLowerCase().contains('chưa hỗ trợ')) {
      return true;
    }
    return false;
  }

  Future<void> _load() async {
    final epoch = ++_epoch;
    setState(() {
      _loading = true;
      _loadError = null;
    });
    await _syncFromServer(epoch: epoch);
    if (mounted && epoch == _epoch) {
      setState(() => _loading = false);
    }
  }

  Future<void> _syncFromServer({required int epoch}) async {
    final address = widget.serverAddress;
    try {
      final statusFuture = _repo
          .fetchStatus(address)
          .catchError((Object e) => DesktopStatus.failure('$e'));
      final policyFuture = _repo
          .fetchPolicy(address)
          .catchError((Object e) => DesktopActionOutcome.failure('$e'));
      final (status, policyOutcome) = await (statusFuture, policyFuture).wait;
      if (!mounted || epoch != _epoch) return;

      if (_isUnsupportedStatus(status)) {
        setState(() {
          _status = status;
          _unsupported = true;
          _loadError = null;
        });
        return;
      }

      if (!status.ok) {
        final msg = status.error.isNotEmpty
            ? status.error
            : 'Không lấy được trạng thái điều khiển desktop.';
        setState(() {
          _unsupported = false;
          _loadError = msg;
          if (policyOutcome.ok && policyOutcome.policy != null) {
            _policy = policyOutcome.policy;
          }
        });
        return;
      }

      final resolvedPolicy = policyOutcome.ok && policyOutcome.policy != null
          ? policyOutcome.policy!
          : status.pointerPolicy;
      final policyErr = !policyOutcome.ok && policyOutcome.error.isNotEmpty
          ? policyOutcome.error
          : null;

      setState(() {
        _status = status;
        _policy = resolvedPolicy;
        _pointerEventsLast10Min = status.pointerEventsLast10Min;
        _unsupported = false;
        _loadError = policyErr;
      });
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _loadError = 'Không lấy được trạng thái điều khiển desktop: $e';
      });
    }
  }

  Future<void> _selectPolicy(PointerPolicy target) async {
    if (_busy || _loading) return;
    if (target == _effectivePolicy) return;
    final epoch = _epoch;
    setState(() {
      _savingPolicy = target;
      _actionError = null;
    });
    try {
      final outcome = await _repo.savePolicy(widget.serverAddress, target);
      if (!mounted || epoch != _epoch) return;
      if (!outcome.ok) {
        final msg = outcome.error.isNotEmpty
            ? outcome.error
            : 'Không lưu được chính sách chuột. Vui lòng thử lại.';
        setState(() => _actionError = msg);
      }
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      setState(() => _actionError = 'Không lưu được chính sách chuột: $e');
    } finally {
      // Đối soát trạng thái thật từ máy chủ (GET policy + GET status) trước khi mở khóa.
      if (mounted && epoch == _epoch) {
        await _syncFromServer(epoch: epoch);
      }
      if (mounted && epoch == _epoch) {
        setState(() => _savingPolicy = null);
      }
    }
  }

  Future<void> _enableA11y() async {
    if (_busy || _loading) return;
    final epoch = _epoch;
    setState(() {
      _enablingA11y = true;
      _actionError = null;
    });
    try {
      final outcome = await _repo.enableA11y(widget.serverAddress);
      if (!mounted || epoch != _epoch) return;
      if (!outcome.ok) {
        final msg = outcome.error.isNotEmpty
            ? outcome.error
            : 'Không mở được trợ năng trên máy chủ.';
        setState(() => _actionError = msg);
      }
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      setState(() => _actionError = 'Không mở được trợ năng: $e');
    } finally {
      if (mounted && epoch == _epoch) {
        await _syncFromServer(epoch: epoch);
      }
      if (mounted && epoch == _epoch) {
        setState(() => _enablingA11y = false);
      }
    }
  }

  String _sessionLabel(String raw) {
    final normalized = raw.trim().toLowerCase();
    return switch (normalized) {
      'wayland' => 'Wayland',
      'x11' => 'X11',
      'macos' => 'macOS',
      '' => 'Không rõ',
      _ => raw.trim(),
    };
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion = reduceMotionOf(context);
    final animDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 200);

    return _CollapsibleSize(
      reduceMotion: reduceMotion,
      duration: animDuration,
      child: _unsupported
          ? const SizedBox.shrink()
          : _buildCard(context, reduceMotion, animDuration),
    );
  }

  Widget _buildCard(
    BuildContext context,
    bool reduceMotion,
    Duration animDuration,
  ) {
    final scheme = context.scheme;
    final statusColors = context.status;
    final textTheme = Theme.of(context).textTheme;
    final status = _status;

    final errors = <(String key, String message)>[
      if (_loadError != null) ('desktop-policy-load-error', _loadError!),
      if (_actionError != null && _actionError != _loadError)
        ('desktop-policy-action-error', _actionError!),
    ];

    return Container(
      key: const ValueKey('desktop-policy-card'),
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                Icons.desktop_windows_rounded,
                size: 18,
                color: scheme.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Điều khiển Desktop & Chính sách chuột',
                  style: textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton(
                key: const ValueKey('desktop-policy-refresh'),
                onPressed: (_busy || _loading) ? null : _load,
                child: const Text('Kiểm tra lại'),
              ),
            ],
          ),
          Text(
            'Áp dụng thống nhất cho AI Agent và điều khiển từ xa trên máy chủ.',
            style: textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          // Vùng hiển thị lỗi tại chỗ (tôn trọng reduceMotionOf)
          _CollapsibleSize(
            reduceMotion: reduceMotion,
            duration: animDuration,
            child: AnimatedSwitcher(
              duration: animDuration,
              child: errors.isEmpty
                  ? const SizedBox.shrink(
                      key: ValueKey('desktop-policy-no-error'),
                    )
                  : Padding(
                      key: ValueKey(errors.map((e) => e.$2).join('|')),
                      padding: const EdgeInsets.only(top: 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final (key, message) in errors)
                            Container(
                              key: ValueKey(key),
                              margin: const EdgeInsets.only(bottom: 4),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 8,
                              ),
                              decoration: BoxDecoration(
                                color: scheme.errorContainer.withAlpha(110),
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(
                                  color: scheme.error.withAlpha(120),
                                ),
                              ),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Icon(
                                    Icons.error_outline_rounded,
                                    size: 16,
                                    color: scheme.error,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      message,
                                      style: textTheme.bodySmall?.copyWith(
                                        color: scheme.error,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
            ),
          ),
          // Thanh trạng thái bận tại chỗ ngay 1 khung hình sau khi bấm
          _CollapsibleSize(
            reduceMotion: reduceMotion,
            duration: animDuration,
            child: AnimatedSwitcher(
              duration: animDuration,
              child: !_busy
                  ? const SizedBox.shrink(key: ValueKey('desktop-policy-idle'))
                  : Container(
                      key: ValueKey(
                        _savingPolicy != null
                            ? 'desktop-policy-busy-save'
                            : 'desktop-policy-busy-a11y',
                      ),
                      margin: const EdgeInsets.only(top: 8),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.primary.withAlpha(24),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: scheme.primary.withAlpha(110),
                        ),
                      ),
                      child: Row(
                        children: [
                          const ThrottledSpinner(size: 14),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _savingPolicy != null
                                  ? 'Đang lưu chính sách...'
                                  : 'Đang bật trợ năng...',
                              key: const ValueKey('desktop-policy-busy-label'),
                              style: textTheme.bodySmall?.copyWith(
                                fontWeight: FontWeight.w600,
                                color: scheme.primary,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
            ),
          ),
          const SizedBox(height: 10),
          AnimatedSwitcher(
            duration: animDuration,
            child: status == null && _loading
                ? Padding(
                    key: const ValueKey('desktop-policy-loading'),
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Row(
                      children: [
                        const ThrottledSpinner(size: 14),
                        const SizedBox(width: 8),
                        Text(
                          'Đang kiểm tra trạng thái desktop...',
                          style: textTheme.bodySmall,
                        ),
                      ],
                    ),
                  )
                : status == null
                ? Padding(
                    key: const ValueKey('desktop-policy-empty'),
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Text(
                      'Chưa có dữ liệu điều khiển desktop từ máy chủ. Bấm "Kiểm tra lại" để tải.',
                      style: textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  )
                : Column(
                    key: const ValueKey('desktop-policy-content'),
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          if (status.session.trim().isNotEmpty)
                            _StatusPill(
                              key: const ValueKey('desktop-session-badge'),
                              icon: Icons.layers_outlined,
                              label: 'Phiên: ${_sessionLabel(status.session)}',
                              color: scheme.onSurfaceVariant,
                            ),
                          _StatusPill(
                            key: const ValueKey('desktop-pointer-events-badge'),
                            icon: Icons.touch_app_outlined,
                            label: 'Chuột 10 phút qua: $_pointerEventsCount',
                            color: _pointerEventsCount > 0
                                ? statusColors.warning
                                : scheme.onSurfaceVariant,
                          ),
                          AnimatedSwitcher(
                            duration: animDuration,
                            child: _StatusPill(
                              key: ValueKey(
                                'desktop-a11y-status-${status.a11yEnabled}',
                              ),
                              icon: status.a11yEnabled
                                  ? Icons.accessibility_new_rounded
                                  : Icons.warning_amber_rounded,
                              label: status.isMacOS
                                  ? (status.a11yEnabled
                                        ? 'Trợ năng: Đã cấp quyền'
                                        : 'Trợ năng: Chưa cấp quyền')
                                  : (status.a11yEnabled
                                        ? 'AT-SPI: Đang bật'
                                        : 'AT-SPI: Chưa bật'),
                              color: status.a11yEnabled
                                  ? statusColors.success
                                  : statusColors.warning,
                            ),
                          ),
                        ],
                      ),
                      // Khu vực bật trợ năng AT-SPI khi đang tắt (thu gọn mượt khi đã bật)
                      _CollapsibleSize(
                        reduceMotion: reduceMotion,
                        duration: animDuration,
                        child: status.a11yEnabled
                            ? const SizedBox.shrink()
                            : Container(
                                key: const ValueKey('desktop-a11y-banner'),
                                margin: const EdgeInsets.only(top: 10),
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: statusColors.warning.withAlpha(22),
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: statusColors.warning.withAlpha(110),
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        status.isMacOS
                                            ? 'Bật Muop Agents Server trong Trợ năng trên Mac rồi bấm Kiểm tra lại.'
                                            : 'Trợ năng AT-SPI đang tắt. Bật để điều khiển cửa sổ mà không cần chiếm chuột.',
                                        style: textTheme.bodySmall?.copyWith(
                                          color: scheme.onSurface,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    FilledButton(
                                      key: const ValueKey(
                                        'desktop-a11y-enable',
                                      ),
                                      onPressed: (_busy || _loading)
                                          ? null
                                          : _enableA11y,
                                      child: Text(
                                        _enablingA11y
                                            ? (status.isMacOS
                                                  ? 'Đang mở…'
                                                  : 'Đang bật...')
                                            : (status.isMacOS
                                                  ? 'Mở Trợ năng'
                                                  : 'Bật trợ năng'),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              'Chính sách chuột',
                              style: textTheme.labelLarge?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          AnimatedSwitcher(
                            duration: animDuration,
                            child: _StatusPill(
                              key: ValueKey(
                                'desktop-policy-active-${_effectivePolicy.apiValue}',
                              ),
                              label: _effectivePolicy.label,
                              color: switch (_effectivePolicy) {
                                PointerPolicy.allow => scheme.primary,
                                PointerPolicy.deny => statusColors.success,
                              },
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      for (var i = 0; i < _policyOptions.length; i++) ...[
                        if (i > 0) const SizedBox(height: 8),
                        _PolicyOptionCard(
                          spec: _policyOptions[i],
                          selected:
                              _effectivePolicy == _policyOptions[i].policy,
                          savingThis: _savingPolicy == _policyOptions[i].policy,
                          locked: _busy || _loading,
                          animDuration: animDuration,
                          onTap: () => _selectPolicy(_policyOptions[i].policy),
                        ),
                      ],
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}

class _CollapsibleSize extends StatelessWidget {
  const _CollapsibleSize({
    required this.reduceMotion,
    required this.duration,
    required this.child,
  });

  final bool reduceMotion;
  final Duration duration;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (reduceMotion) return child;
    return AnimatedSize(
      duration: duration,
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: child,
    );
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({
    super.key,
    required this.label,
    required this.color,
    this.icon,
  });

  final String label;
  final Color color;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withAlpha(26),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withAlpha(110)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 13, color: color),
            const SizedBox(width: 4),
          ],
          Text(
            label,
            style: textTheme.labelSmall?.copyWith(
              color: color,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

class _PolicyOptionCard extends StatelessWidget {
  const _PolicyOptionCard({
    required this.spec,
    required this.selected,
    required this.savingThis,
    required this.locked,
    required this.animDuration,
    required this.onTap,
  });

  final _PolicyOptionSpec spec;
  final bool selected;
  final bool savingThis;
  final bool locked;
  final Duration animDuration;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    final borderColor = selected
        ? scheme.primary
        : savingThis
        ? scheme.primary.withAlpha(150)
        : scheme.outlineVariant;
    final backgroundColor = selected
        ? scheme.primary.withAlpha(24)
        : scheme.surfaceContainer;

    return Semantics(
      button: true,
      selected: selected,
      enabled: !locked,
      inMutuallyExclusiveGroup: true,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: ValueKey('desktop-policy-option-${spec.policy.apiValue}'),
          borderRadius: BorderRadius.circular(10),
          onTap: locked ? null : onTap,
          child: AnimatedContainer(
            duration: animDuration,
            curve: Curves.easeOutCubic,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: backgroundColor,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: borderColor, width: selected ? 1.5 : 1),
            ),
            child: Opacity(
              opacity: locked && !selected && !savingThis ? 0.65 : 1.0,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: savingThis
                        ? const ThrottledSpinner(size: 18, strokeWidth: 2)
                        : AnimatedContainer(
                            key: ValueKey(
                              'desktop-policy-radio-${spec.policy.apiValue}-$selected',
                            ),
                            duration: animDuration,
                            width: 18,
                            height: 18,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: selected
                                    ? scheme.primary
                                    : scheme.outline,
                                width: selected ? 5 : 1.5,
                              ),
                            ),
                          ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              spec.icon,
                              size: 15,
                              color: selected
                                  ? scheme.primary
                                  : scheme.onSurfaceVariant,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                spec.title,
                                style: textTheme.bodyMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                  color: scheme.onSurface,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          spec.description,
                          style: textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
