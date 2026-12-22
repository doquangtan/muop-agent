import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/accounts_common/presentation/account_widgets.dart';
import 'package:muop_agent/features/codex_auth/data/codex_auth_repository_impl.dart';
import 'package:muop_agent/features/codex_auth/domain/codex_auth_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_repository.dart';

/// Đăng nhập / đăng xuất tài khoản OpenAI Codex (ChatGPT) trên máy server.
/// Là một section nhúng trong màn Cài đặt → Tài khoản hoặc bước Đăng nhập của wizard.
class CodexAuthSection extends StatefulWidget {
  const CodexAuthSection({
    super.key,
    required this.serverAddress,
    this.repository,
    this.quotaRepository,
    this.showQuota = false,
  });

  final String serverAddress;
  final CodexAuthRepository? repository;
  final QuotaRepository? quotaRepository;

  /// Hiện khối quota trong thẻ tài khoản khi đã đăng nhập (bật ở màn Cài đặt → Tài khoản)
  final bool showQuota;

  @override
  State<CodexAuthSection> createState() => CodexAuthSectionState();
}

class CodexAuthSectionState extends State<CodexAuthSection> {
  CodexAuthRepository? _defaultRepo;

  CodexAuthRepository get _repo =>
      widget.repository ??
      (_defaultRepo ??= CodexAuthRepositoryImpl(AppDependencies.socket));

  QuotaRepository get _quotaRepo =>
      widget.quotaRepository ?? AppDependencies.quota;

  CodexAuthState? _state;
  QuotaReport? _quota;
  int _quotaReqSeq = 0;
  bool _loading = true;
  String? _busyLabel;
  String? _actionError;
  StreamSubscription<CodexAuthState>? _updatesSub;

  bool get _busy => _busyLabel != null;

  @override
  void initState() {
    super.initState();
    _updatesSub = _repo.updates.listen(_onUpdate);
    _reload();
  }

  @override
  void didUpdateWidget(covariant CodexAuthSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.repository != widget.repository) {
      _updatesSub?.cancel();
      _updatesSub = _repo.updates.listen(_onUpdate);
      _reload();
    } else if (oldWidget.serverAddress != widget.serverAddress) {
      _reload();
    }
  }

  @override
  void dispose() {
    _updatesSub?.cancel();
    super.dispose();
  }

  /// Tải lại trạng thái (nút làm mới của màn Tài khoản)
  Future<void> reload() => _reload();

  /// Làm mới quota nếu tài khoản Codex đang đăng nhập (gọi khi server phát `quotas:update`)
  void refreshQuotaIfLoggedIn() {
    if (widget.showQuota && _state?.loggedIn == true) {
      unawaited(_refreshQuota());
    }
  }

  Future<void> _refreshQuota() async {
    if (!widget.showQuota || _state?.loggedIn != true) return;
    final seq = ++_quotaReqSeq;
    final prev = _quota;
    setState(() {
      _quota = prev != null && prev.hasData
          ? QuotaReport(
              provider: kQuotaProviderCodex,
              groups: prev.groups,
              loading: true,
            )
          : QuotaReport.loading(kQuotaProviderCodex);
    });
    QuotaReport? report;
    try {
      report = await _quotaRepo.fetchProvider(
        widget.serverAddress,
        kQuotaProviderCodex,
      );
    } catch (_) {
      report = null;
    }
    if (!mounted || seq != _quotaReqSeq) return;
    if (_state?.loggedIn != true) {
      setState(() => _quota = null);
      return;
    }
    setState(() {
      _quota =
          report ??
          QuotaReport.missing(
            kQuotaProviderCodex,
            'Không kết nối được server',
          );
    });
  }

  Future<void> _reload() async {
    setState(() {
      _loading = true;
      _actionError = null;
    });
    final restRes = await _repo.fetchStatusRest(widget.serverAddress);
    final res = restRes ?? await _repo.fetchStatus();
    if (!mounted) return;
    setState(() {
      _loading = false;
      _state = res;
      if (!res.loggedIn) _quota = null;
    });
    if (widget.showQuota && res.ok && res.loggedIn) {
      unawaited(_refreshQuota());
    }
  }

  /// Đối soát trạng thái thật bằng REST GET sau mỗi thao tác hoặc khi lỗi/quá giờ.
  Future<void> _reconcileStatus({bool preserveError = false}) async {
    final actual = await _repo.fetchStatusRest(widget.serverAddress);
    if (!mounted || actual == null) return;
    final prevError = _actionError;
    _onUpdate(actual);
    if (preserveError && prevError != null && _actionError == null) {
      setState(() => _actionError = prevError);
    }
  }

  void _onUpdate(
    CodexAuthState res, {
    String fallbackError = 'Thao tác thất bại',
  }) {
    if (!mounted) return;
    final wasLoggedIn = _state?.loggedIn ?? false;
    setState(() {
      _loading = false;
      _busyLabel = null;
      if (res.ok) {
        _state = res;
        _actionError = null;
      } else {
        _state = CodexAuthState(
          ok: true,
          loggedIn: res.loggedIn,
          email: res.email,
          planType: res.planType,
          loginUrl: res.loginUrl,
          error: '',
          phase: res.phase,
        );
        _actionError = res.error.isEmpty ? fallbackError : res.error;
      }
    });
    final nowLoggedIn = _state?.loggedIn ?? false;
    if (wasLoggedIn && !nowLoggedIn) {
      _quotaReqSeq++;
      setState(() => _quota = null);
    } else if (widget.showQuota &&
        nowLoggedIn &&
        (!wasLoggedIn || _quota == null)) {
      unawaited(_refreshQuota());
    }
    if (!wasLoggedIn && nowLoggedIn) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('Đã đăng nhập OpenAI Codex')),
      );
    }
  }

  Future<void> _startLogin() async {
    if (_busy) return;
    setState(() {
      _busyLabel = 'Đang tạo link đăng nhập…';
      _actionError = null;
    });
    final res = await _repo.startLogin();
    if (!mounted) return;
    _onUpdate(res, fallbackError: 'Không bắt đầu được đăng nhập Codex');
    await _reconcileStatus(preserveError: !res.ok);
  }

  Future<void> _cancelLogin() async {
    if (_busy) return;
    setState(() {
      _busyLabel = 'Đang hủy đăng nhập…';
      _actionError = null;
    });
    final res = await _repo.cancelLogin();
    if (!mounted) return;
    _onUpdate(res, fallbackError: 'Không hủy được phiên đăng nhập');
    await _reconcileStatus(preserveError: !res.ok);
  }

  Future<void> _confirmLogout() async {
    if (_busy) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Đăng xuất Codex?'),
        content: const Text(
          'OpenAI Codex trên server sẽ mất đăng nhập và xóa danh sách model/quota Codex đã lưu cho tới khi đăng nhập lại.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Hủy'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Đăng xuất'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    setState(() {
      _busyLabel = 'Đang đăng xuất…';
      _actionError = null;
    });
    final res = await _repo.logout();
    if (!mounted) return;
    _onUpdate(res, fallbackError: 'Không đăng xuất được Codex');
    await _reconcileStatus(preserveError: !res.ok);
  }

  Future<void> _openLink(String url) async {
    final uri = Uri.tryParse(url);
    final opened =
        uri != null &&
        await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!mounted || opened) return;
    setState(
      () => _actionError =
          'Không mở được trình duyệt. Hãy sao chép link rồi mở thủ công.',
    );
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final animDuration = reduceMotionOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 220);

    if (_loading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 24),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ThrottledSpinner(size: 32, strokeWidth: 3.5),
              SizedBox(height: 8),
              Text('Đang kiểm tra tài khoản Codex…'),
            ],
          ),
        ),
      );
    }
    if (_state == null || !_state!.ok) {
      return _ErrorView(
        message: _state?.error.isNotEmpty == true
            ? _state!.error
            : 'Không tải được trạng thái Codex. Nếu chưa cài CLI, chạy: npm i -g @openai/codex',
        onRetry: reload,
        textTheme: textTheme,
      );
    }

    final state = _state!;
    final Widget actionBody;
    if (state.loggedIn) {
      actionBody = AccountLogoutButton(
        key: const ValueKey('codex-logged-in'),
        busy: _busy,
        onLogout: _confirmLogout,
      );
    } else if (state.awaitingLogin) {
      actionBody = _WaitingLoginSection(
        key: const ValueKey('codex-waiting-login'),
        url: state.loginUrl,
        busy: _busy,
        busyLabel: _busyLabel,
        onOpen: () => _openLink(state.loginUrl),
        onCancel: _cancelLogin,
      );
    } else {
      actionBody = _LoggedOutSection(
        key: const ValueKey('codex-logged-out'),
        busy: _busy,
        busyLabel: _busyLabel,
        onStart: _startLogin,
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AccountStatusCard(
          loggedIn: state.loggedIn,
          email: state.email,
          badge: state.loggedIn ? state.planType : '',
          description: state.loggedIn
              ? 'OpenAI Codex trên server đang sẵn sàng phục vụ các phiên chat.'
              : 'Codex chưa có tài khoản. Hãy đăng nhập ChatGPT để kích hoạt các model codex:*. Nếu chưa cài CLI, chạy: npm i -g @openai/codex',
          quota: widget.showQuota && state.loggedIn ? _quota : null,
          onRefreshQuota: widget.showQuota && state.loggedIn
              ? _refreshQuota
              : null,
        ),
        const SizedBox(height: 12),
        AnimatedSize(
          duration: animDuration,
          curve: Curves.easeOutCubic,
          alignment: Alignment.topLeft,
          child: AnimatedSwitcher(
            duration: animDuration,
            switchInCurve: Curves.easeOutCubic,
            switchOutCurve: Curves.easeInCubic,
            child: actionBody,
          ),
        ),
        if (_actionError != null) ...[
          const SizedBox(height: 12),
          _ErrorBanner(message: _actionError!),
        ],
      ],
    );
  }
}

class _LoggedOutSection extends StatelessWidget {
  const _LoggedOutSection({
    super.key,
    required this.busy,
    required this.busyLabel,
    required this.onStart,
  });

  final bool busy;
  final String? busyLabel;
  final VoidCallback onStart;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.centerLeft,
      child: FilledButton.icon(
        key: const Key('codex-login-button'),
        onPressed: busy ? null : onStart,
        icon: busy
            ? const ThrottledSpinner(size: 16, strokeWidth: 2)
            : const Icon(Icons.login_rounded),
        label: Text(busyLabel ?? 'Đăng nhập bằng ChatGPT'),
      ),
    );
  }
}

class _WaitingLoginSection extends StatelessWidget {
  const _WaitingLoginSection({
    super.key,
    required this.url,
    required this.busy,
    required this.busyLabel,
    required this.onOpen,
    required this.onCancel,
  });

  final String url;
  final bool busy;
  final String? busyLabel;
  final VoidCallback onOpen;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '1. Mở link và đăng nhập tài khoản ChatGPT của bạn.\n'
          '2. Sau khi hoàn tất trên trình duyệt, trạng thái sẽ tự cập nhật qua máy chủ.',
          style: textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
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
                if (url.isNotEmpty) ...[
                  SelectableText(
                    url,
                    maxLines: 3,
                    style: textTheme.bodySmall?.copyWith(
                      fontFamily: 'monospace',
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.tonalIcon(
                        key: const Key('codex-open-link'),
                        onPressed: busy ? null : onOpen,
                        icon: const Icon(Icons.open_in_new_rounded, size: 18),
                        label: const Text('Mở link'),
                      ),
                      OutlinedButton.icon(
                        key: const Key('codex-copy-link'),
                        onPressed: busy
                            ? null
                            : () {
                                Clipboard.setData(ClipboardData(text: url));
                                ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                                  const SnackBar(
                                    content: Text('Đã sao chép link'),
                                  ),
                                );
                              },
                        icon: const Icon(Icons.copy_rounded, size: 18),
                        label: const Text('Sao chép'),
                      ),
                    ],
                  ),
                ] else
                  Row(
                    children: [
                      const ThrottledSpinner(size: 16, strokeWidth: 2),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Đang chờ link đăng nhập từ máy chủ…',
                          style: textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 10),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            key: const Key('codex-cancel-login'),
            onPressed: busy ? null : onCancel,
            icon: busy
                ? const ThrottledSpinner(size: 14, strokeWidth: 2)
                : const Icon(Icons.close_rounded, size: 18),
            label: Text(busyLabel ?? 'Hủy đăng nhập'),
          ),
        ),
      ],
    );
  }
}

class _ErrorBanner extends StatelessWidget {
  const _ErrorBanner({required this.message});
  final String message;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    return Material(
      color: scheme.errorContainer,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            Icon(
              Icons.error_outline_rounded,
              color: scheme.onErrorContainer,
              size: 20,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                message,
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onErrorContainer,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ErrorView extends StatelessWidget {
  const _ErrorView({
    required this.message,
    required this.onRetry,
    required this.textTheme,
  });

  final String message;
  final VoidCallback onRetry;
  final TextTheme textTheme;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.cloud_off_rounded, size: 48, color: scheme.error),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: textTheme.bodyMedium?.copyWith(color: scheme.error),
            ),
            const SizedBox(height: 16),
            FilledButton.tonalIcon(
              onPressed: onRetry,
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('Thử lại'),
            ),
          ],
        ),
      ),
    );
  }
}
