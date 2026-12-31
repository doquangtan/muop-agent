import 'dart:async';

import 'package:muop_agent/core/theme/ai_brand.dart';
import 'package:muop_agent/core/widgets/ai_brand_icon.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/widgets/throttled_spinner.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/glass_scaffold.dart';
import 'package:muop_agent/features/accounts_common/domain/cli_sandbox_entities.dart';
import 'package:muop_agent/features/accounts_common/presentation/account_widgets.dart';
import 'package:muop_agent/features/agy_auth/data/agy_verification_api.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_auth_entities.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_auth_repository.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_sandbox_entities.dart';
import 'package:muop_agent/features/agy_auth/presentation/agy_login_panel.dart';
import 'package:muop_agent/features/agy_auth/presentation/agy_sandbox_section.dart';
import 'package:muop_agent/features/agy_auth/presentation/agy_verification_banner.dart';
import 'package:muop_agent/features/claude_auth/domain/claude_auth_repository.dart';
import 'package:muop_agent/features/claude_auth/presentation/claude_auth_section.dart';
import 'package:muop_agent/features/codex_auth/domain/codex_auth_entities.dart';
import 'package:muop_agent/features/codex_auth/presentation/codex_auth_section.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_repository.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:muop_agent/core/state/server_address_provider.dart';

/// Màn hình Tài khoản: đăng nhập / đăng xuất agy trên máy server, và trạng thái Claude Code CLI.
/// Đăng nhập: server mở terminal SSH chạy agy, người dùng tự đăng nhập trong terminal đó
/// (khung đăng nhập dùng chung với wizard: [AgyLoginPanel]).
/// Màn gắn với server đang kết nối: đổi địa chỉ (provider toàn cục) thì dựng lại và tải lại dữ liệu
class AccountsScreen extends ConsumerWidget {
  const AccountsScreen({
    super.key,
    this.repository,
    this.sandboxRepository,
    this.claudeRepository,
    this.claudeSandboxRepository,
    this.codexRepository,
    this.codexSandboxRepository,
    this.quotaRepository,
  });

  final AgyAuthRepository? repository;
  final AgySandboxRepository? sandboxRepository;
  final ClaudeAuthRepository? claudeRepository;
  final CliSandboxRepository? claudeSandboxRepository;
  final CodexAuthRepository? codexRepository;
  final CliSandboxRepository? codexSandboxRepository;
  final QuotaRepository? quotaRepository;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final serverAddress = ref.watch(serverAddressProvider);
    return AccountsScreenView(
      key: ValueKey(serverAddress),
      serverAddress: serverAddress,
      repository: repository,
      sandboxRepository: sandboxRepository,
      claudeRepository: claudeRepository,
      claudeSandboxRepository: claudeSandboxRepository,
      codexRepository: codexRepository,
      codexSandboxRepository: codexSandboxRepository,
      quotaRepository: quotaRepository,
    );
  }
}

class AccountsScreenView extends StatefulWidget {
  /// Nhúng vào màn khác (tab Cài đặt): chỉ trả phần thân, không có AppBar/Scaffold riêng
  final bool embedded;

  const AccountsScreenView({
    super.key,
    this.embedded = false,
    required this.serverAddress,
    this.repository,
    this.sandboxRepository,
    this.claudeRepository,
    this.claudeSandboxRepository,
    this.codexRepository,
    this.codexSandboxRepository,
    this.quotaRepository,
  });

  final String serverAddress;

  /// Mặc định dùng repository của app; test có thể truyền bản giả
  final AgyAuthRepository? repository;

  /// Repository tài khoản sandbox agy (mặc định của app; test có thể truyền bản giả)
  final AgySandboxRepository? sandboxRepository;

  /// Repository đăng nhập Claude (mặc định của app; test có thể truyền bản giả)
  final ClaudeAuthRepository? claudeRepository;
  final CliSandboxRepository? claudeSandboxRepository;

  /// Repository đăng nhập OpenAI Codex (mặc định của app; test có thể truyền bản giả)
  final CodexAuthRepository? codexRepository;
  final CliSandboxRepository? codexSandboxRepository;

  /// Repository đọc quota (mặc định của app; test có thể truyền bản giả)
  final QuotaRepository? quotaRepository;

  @override
  State<AccountsScreenView> createState() => _AccountsScreenState();
}

class _AccountsScreenState extends State<AccountsScreenView> {
  AgyAuthRepository get _repo => widget.repository ?? AppDependencies.agyAuth;
  QuotaRepository get _quotaRepo =>
      widget.quotaRepository ?? AppDependencies.quota;

  AgyAuthState? _state;
  bool _loading = true;
  bool _busy = false;
  AccountsStatus _accounts = AccountsStatus.empty;
  QuotaReport? _agyQuota;
  int _quotaReqSeq = 0;
  final _sandboxKey = GlobalKey<AgySandboxSectionState>();
  final _claudeKey = GlobalKey<ClaudeAuthSectionState>();
  final _codexKey = GlobalKey<CodexAuthSectionState>();

  /// Lỗi của thao tác vừa làm (đăng nhập, đăng xuất)
  String? _actionError;

  /// Nhận trạng thái do server đẩy qua socket (khi đăng nhập xong, bị hủy, hết hạn...)
  StreamSubscription<AgyAuthState>? _updatesSub;

  /// Nhận tín hiệu `quotas:update` từ server để làm mới quota trong thẻ khi đang mở cài đặt
  StreamSubscription<void>? _quotasSub;

  @override
  void initState() {
    super.initState();
    _updatesSub = _repo.updates.listen((s) => _onUpdate(s));
    if (widget.quotaRepository == null) {
      _quotasSub = AppDependencies.sessions.quotasChangedStream.listen((_) {
        if (!mounted) return;
        if (_state?.loggedIn == true) unawaited(_refreshAgyQuota());
        _sandboxKey.currentState?.refreshQuotasIfLoggedIn();
        _claudeKey.currentState?.refreshQuotaIfLoggedIn();
        _codexKey.currentState?.refreshQuotaIfLoggedIn();
      });
    }
    _reload();
  }

  @override
  void dispose() {
    _updatesSub?.cancel();
    _quotasSub?.cancel();
    super.dispose();
  }

  Future<void> _refreshAgyQuota() async {
    if (_state?.loggedIn != true) return;
    final seq = ++_quotaReqSeq;
    final prev = _agyQuota;
    setState(() {
      _agyQuota = prev != null && prev.hasData
          ? QuotaReport(
              provider: kQuotaProviderAgy,
              groups: prev.groups,
              loading: true,
            )
          : QuotaReport.loading(kQuotaProviderAgy);
    });
    QuotaReport? report;
    try {
      report = await _quotaRepo.fetchProvider(
        widget.serverAddress,
        kQuotaProviderAgy,
      );
    } catch (_) {
      report = null;
    }
    if (!mounted || seq != _quotaReqSeq) return;
    if (_state?.loggedIn != true) {
      setState(() => _agyQuota = null);
      return;
    }
    setState(() {
      _agyQuota =
          report ??
          QuotaReport.missing(kQuotaProviderAgy, 'Không kết nối được server');
    });
  }

  Future<void> _reload() async {
    setState(() {
      _loading = true;
      _actionError = null;
    });
    // Hiện ngay trạng thái nhanh (agy:auth:status), không chờ check
    var res = await _repo.fetchStatus();
    if (!res.ok) res = await _repo.checkStatus();
    if (!mounted) return;
    setState(() {
      _loading = false;
      _state = res;
      if (!res.loggedIn) _agyQuota = null;
    });
    if (res.ok && res.loggedIn) {
      unawaited(_refreshAgyQuota());
    }
    await _refreshAccounts();
    // Kiểm tra login bằng agy:auth:check (mở SSH chạy agy, ~10 giây) chạy nền, cập nhật khi xong
    if (res.ok) {
      final checked = await _repo.checkStatus();
      if (!mounted || _busy || !checked.ok) return;
      _onUpdate(checked);
    }
  }

  Future<void> _refreshAccounts() async {
    final accounts = await _repo.fetchAccounts();
    if (!mounted) return;
    setState(() => _accounts = accounts);
  }

  /// Áp dụng trạng thái từ server: ack của một lệnh hoặc event `agy:auth:update`.
  /// Khi thất bại, giữ trạng thái đăng nhập theo server và hiện lỗi.
  void _onUpdate(
    AgyAuthState res, {
    String fallbackError = 'Thao tác thất bại',
  }) {
    if (!mounted) return;
    final wasLoggedIn = _state?.loggedIn ?? false;
    setState(() {
      _loading = false;
      _busy = false;
      if (res.ok) {
        _state = res;
        _actionError = null;
      } else {
        // Giữ bước và link đang có: lỗi (ví dụ mã sai) không được làm màn hình rơi khỏi bước nhập mã
        _state = res.displayed;
        _actionError = res.error.isEmpty ? fallbackError : res.error;
      }
    });
    final nowLoggedIn = _state?.loggedIn ?? false;
    if (wasLoggedIn && !nowLoggedIn) {
      // Đã đăng xuất: bỏ email, gói và quota cũ ngay, không chờ tải lại
      _quotaReqSeq++;
      setState(() {
        _accounts = AccountsStatus.empty;
        _agyQuota = null;
      });
      _refreshAccounts();
    } else if (!wasLoggedIn && nowLoggedIn) {
      // Vừa đăng nhập: tải ngay. Khi server lưu xong email và gói, nó phát lại agy:auth:update và màn hình tải lại
      _refreshAccounts();
      unawaited(_refreshAgyQuota());
    } else if (res.ok && res.loggedIn) {
      // Định kỳ hoặc sau khi server lấy lại thông tin: tải lại để hiện thông tin mới
      _refreshAccounts();
      if (_agyQuota == null) unawaited(_refreshAgyQuota());
    }
    if (!wasLoggedIn && (_state?.loggedIn ?? false)) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Đã đăng nhập agy')));
    }
  }

  Future<void> _startLogin() async {
    setState(() {
      _busy = true;
      _actionError = null;
    });
    final res = await _repo.startLogin();
    if (!mounted) return;
    _onUpdate(res, fallbackError: 'Không bắt đầu được đăng nhập');
  }

  Future<AgyAuthState> _submitCode(String code) async {
    setState(() {
      _busy = true;
      _actionError = null;
    });
    final res = await _repo.submitCode(code);
    if (!mounted) return res;
    _onUpdate(res, fallbackError: 'Mã xác thực không hợp lệ');
    return res;
  }

  Future<void> _cancelLogin() async {
    setState(() {
      _busy = true;
      _actionError = null;
    });
    final res = await _repo.cancelLogin();
    if (!mounted) return;
    _onUpdate(res, fallbackError: 'Không hủy được phiên đăng nhập');
  }

  Future<void> _confirmLogout() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Đăng xuất agy?'),
        content: const Text(
          'Agy trên server sẽ mất đăng nhập. Antigravity IDE dùng chung tài khoản này cũng sẽ bị đăng xuất.',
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
      _busy = true;
      _actionError = null;
    });
    final res = await _repo.logout();
    if (!mounted) return;
    _onUpdate(res, fallbackError: 'Không đăng xuất được');
    // Lỗi hoặc hết giờ: hỏi trạng thái thật của server (giữ thông báo lỗi đang hiện)
    if (!res.ok) _syncStatusAfterFailure();
  }

  Future<AgyVerificationRecheckResult> _recheckVerification() async {
    final res = await recheckAgyVerification(widget.serverAddress);
    if (mounted) {
      final actual = await _repo.fetchStatus();
      if (mounted && actual.ok) {
        setState(() {
          _state = actual;
          if (!actual.loggedIn) _agyQuota = null;
        });
      }
      await _refreshAccounts();
      if (mounted && _state?.loggedIn == true) {
        unawaited(_refreshAgyQuota());
      }
    }
    return res;
  }

  /// Sau lệnh lỗi hoặc hết giờ, trạng thái trên màn có thể đã cũ: hỏi server và áp dụng, không xóa thông báo lỗi
  Future<void> _syncStatusAfterFailure() async {
    final actual = await _repo.fetchStatus();
    if (!mounted || !actual.ok) return;
    setState(() {
      _state = actual;
      if (!actual.loggedIn) {
        _accounts = AccountsStatus.empty;
        _agyQuota = null;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;

    final Widget agySection = Column(
      key: const Key('account-card-agy'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _SectionTitle(
          text: 'Antigravity (agy)',
          textTheme: textTheme,
          brand: AiBrand.antigravity,
        ),
        const SizedBox(height: 8),
        if (_loading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 28),
            child: Center(child: ThrottledSpinner(size: 32, strokeWidth: 3.5)),
          )
        else if (_state == null || !_state!.ok)
          _ErrorView(
            message: _state?.error.isNotEmpty == true
                ? _state!.error
                : 'Không tải được trạng thái agy',
            onRetry: _reload,
            textTheme: textTheme,
          )
        else ...[
          AccountStatusCard(
            loggedIn: _state!.loggedIn,
            email: _accounts.agyEmail,
            badge: _state!.loggedIn ? _accounts.agyPlan : '',
            description: _state!.loggedIn && _accounts.agyEmail.isEmpty
                ? 'Agy trên server đang dùng tài khoản Google đã đăng nhập.'
                : _state!.loggedIn
                ? 'Tài khoản agy trên server đang phục vụ các phiên chat.'
                : 'Agy chưa có tài khoản. Chat với agy sẽ thất bại cho tới khi đăng nhập.',
            quota: _state!.loggedIn ? _agyQuota : null,
            onRefreshQuota: _state!.loggedIn ? _refreshAgyQuota : null,
          ),
          const SizedBox(height: 12),
          if (_state!.needsVerification) ...[
            AgyVerificationBanner(
              url: _state!.verificationUrl,
              message: _state!.verificationMessage,
              onRecheck: _recheckVerification,
            ),
            const SizedBox(height: 12),
          ],
          if (_state!.loggedIn)
            AccountLogoutButton(busy: _busy, onLogout: _confirmLogout)
          else if (_state!.loginFlowActive)
            AgyLoginPanel(
              state: _state!,
              busy: _busy,
              onRestart: _startLogin,
              onCancel: _cancelLogin,
              onSubmitCode: _submitCode,
              terminalHeight: 360,
            )
          else
            _LoggedOutSection(busy: _busy, onStart: _startLogin),
          if (_actionError != null) ...[
            const SizedBox(height: 12),
            _ErrorBanner(message: _actionError!),
          ],
        ],
        AgySandboxSection(
          key: _sandboxKey,
          serverAddress: widget.serverAddress,
          repository: widget.sandboxRepository,
        ),
      ],
    );

    final Widget claudeSection = Column(
      key: const Key('account-card-claude'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _SectionTitle(
          text: 'Claude Code CLI',
          textTheme: textTheme,
          brand: AiBrand.claude,
        ),
        const SizedBox(height: 8),
        ClaudeAuthSection(
          key: _claudeKey,
          serverAddress: widget.serverAddress,
          repository: widget.claudeRepository,
          sandboxRepository:
              widget.claudeSandboxRepository ?? AppDependencies.claudeSandbox,
          quotaRepository: widget.quotaRepository,
          showQuota: true,
        ),
      ],
    );

    final Widget codexSection = Column(
      key: const Key('account-card-codex'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _SectionTitle(
          text: 'OpenAI Codex',
          textTheme: textTheme,
          brand: AiBrand.codex,
        ),
        const SizedBox(height: 8),
        CodexAuthSection(
          key: _codexKey,
          serverAddress: widget.serverAddress,
          repository: widget.codexRepository,
          sandboxRepository:
              widget.codexSandboxRepository ?? AppDependencies.codexSandbox,
          quotaRepository: widget.quotaRepository,
          showQuota: true,
        ),
      ],
    );

    final Widget content = LayoutBuilder(
      builder: (context, constraints) {
        final isDesktopGrid = constraints.maxWidth >= 720;
        if (isDesktopGrid) {
          return SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
            child: Row(
              key: const Key('accounts-desktop-grid'),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: agySection),
                const SizedBox(width: 16),
                Expanded(child: claudeSection),
                const SizedBox(width: 16),
                Expanded(child: codexSection),
              ],
            ),
          );
        }
        return SingleChildScrollView(
          key: const Key('accounts-mobile-list'),
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              agySection,
              const SizedBox(height: 28),
              claudeSection,
              const SizedBox(height: 28),
              codexSection,
            ],
          ),
        );
      },
    );
    if (widget.embedded) return content;
    return GlassScreenScaffold(
      title: 'Tài khoản',
      actions: [
        IconButton(
          tooltip: 'Kiểm tra lại',
          onPressed: _loading || _busy
              ? null
              : () {
                  _sandboxKey.currentState?.reload();
                  _claudeKey.currentState?.reload();
                  _codexKey.currentState?.reload();
                  _reload();
                },
          icon: const Icon(Icons.refresh_rounded),
        ),
      ],
      body: content,
    );
  }
}

class _LoggedOutSection extends StatelessWidget {
  const _LoggedOutSection({required this.busy, required this.onStart});
  final bool busy;
  final VoidCallback onStart;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.centerLeft,
      child: FilledButton.icon(
        onPressed: busy ? null : onStart,
        icon: busy
            ? const ThrottledSpinner(size: 16, strokeWidth: 2)
            : const Icon(Icons.login_rounded),
        label: const Text('Đăng nhập bằng Google'),
      ),
    );
  }
}

class _ErrorBanner extends StatelessWidget {
  const _ErrorBanner({required this.message});
  final String message;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.errorContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            Icons.error_outline_rounded,
            size: 18,
            color: scheme.onErrorContainer,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: scheme.onErrorContainer),
            ),
          ),
        ],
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
            Icon(Icons.cloud_off_rounded, size: 40, color: scheme.error),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: textTheme.bodyMedium,
            ),
            const SizedBox(height: 12),
            OutlinedButton(onPressed: onRetry, child: const Text('Thử lại')),
          ],
        ),
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle({
    required this.text,
    required this.textTheme,
    required this.brand,
  });
  final String text;
  final TextTheme textTheme;
  final AiBrand brand;

  @override
  Widget build(BuildContext context) {
    return AiBrandBadge(
      brand: brand,
      label: text,
      iconSize: 18,
      filled: false,
      style: textTheme.titleSmall,
    );
  }
}
