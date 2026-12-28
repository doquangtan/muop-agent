import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/accounts_common/domain/cli_sandbox_entities.dart';
import 'package:muop_agent/features/accounts_common/presentation/account_widgets.dart';
import 'package:muop_agent/features/claude_auth/domain/claude_auth_entities.dart';
import 'package:muop_agent/features/claude_auth/domain/claude_auth_repository.dart';
import 'package:muop_agent/features/codex_auth/domain/codex_auth_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_repository.dart';

/// Khả năng chạy bwrap phụ thuộc máy chủ. App di động cũng có thể
/// quản lý tài khoản trên máy chủ Linux.
class CliSandboxSection extends StatefulWidget {
  const CliSandboxSection({
    super.key,
    required this.provider,
    required this.serverAddress,
    this.repository,
    this.claudeAuth,
    this.codexAuth,
    this.quotaRepository,
  });

  final CliSandboxProvider provider;
  final String serverAddress;
  final CliSandboxRepository? repository;
  final ClaudeSandboxAuthRepository? claudeAuth;
  final CodexSandboxAuthRepository? codexAuth;
  final QuotaRepository? quotaRepository;

  bool get _claude => provider == CliSandboxProvider.claude;
  String get _name => _claude ? 'Claude' : 'Codex';
  CliSandboxRepository get _repo =>
      repository ??
      (_claude ? AppDependencies.claudeSandbox : AppDependencies.codexSandbox);

  @override
  State<CliSandboxSection> createState() => CliSandboxSectionState();
}

const _timeout = Duration(seconds: 30);
const _late = 'Máy chủ phản hồi quá lâu. Hãy thử lại.';
const _offline = 'Không kết nối được máy chủ. Hãy thử lại.';

Future<CliSandboxResult<T>> _request<T>(
  Future<CliSandboxResult<T>> Function() send,
) async {
  try {
    return await send().timeout(_timeout);
  } on TimeoutException {
    return CliSandboxResult.failure(_late);
  } catch (_) {
    return CliSandboxResult.failure(_offline);
  }
}

Widget _resize(BuildContext context, {required Widget child}) {
  if (reduceMotionOf(context)) return child;
  return AnimatedSize(
    duration: const Duration(milliseconds: 220),
    alignment: Alignment.topLeft,
    curve: Curves.easeOutCubic,
    child: child,
  );
}

class CliSandboxSectionState extends State<CliSandboxSection>
    with WidgetsBindingObserver {
  StreamSubscription<void>? _connection;
  bool? _supported;
  List<CliSandboxAccount>? _accounts;
  String? _loadError;
  String? _createError;
  bool _creating = false;
  bool _loading = false;
  int _generation = 0;
  int _listSeq = 0;
  int _refresh = 0;

  @override
  void initState() {
    super.initState();
    if (kIsWeb) return;
    WidgetsBinding.instance.addObserver(this);
    _connection = AppDependencies.socket.connectEvents.listen((_) => reload());
    reload();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) reload();
  }

  @override
  void didUpdateWidget(CliSandboxSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.serverAddress != widget.serverAddress ||
        oldWidget.provider != widget.provider ||
        oldWidget.repository != widget.repository) {
      _generation++;
      _listSeq++;
      _supported = null;
      _accounts = null;
      _createError = null;
      _creating = false;
      reload();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _connection?.cancel();
    super.dispose();
  }

  Future<void> reload() async {
    if (kIsWeb || !mounted) return;
    final seq = ++_listSeq;
    setState(() {
      _loading = true;
      _loadError = null;
    });
    final result = await _request(
      () => widget._repo.fetchAvailability(widget.serverAddress),
    );
    if (!mounted || seq != _listSeq) return;
    if (!result.ok || result.data?.supported != true) {
      setState(() {
        _loading = false;
        if (!result.ok) {
          _loadError = result.error;
        } else {
          _supported = false;
          _accounts = null;
        }
      });
      return;
    }
    setState(() => _supported = true);
    await _list(refreshAuth: true);
  }

  Future<void> _list({bool refreshAuth = false}) async {
    if (!mounted || _supported != true) return;
    final seq = ++_listSeq;
    final result = await _request(
      () => widget._repo.listAccounts(widget.serverAddress),
    );
    if (!mounted || seq != _listSeq) return;
    setState(() {
      _loading = false;
      _loadError = result.ok ? null : result.error;
      if (result.ok) _accounts = result.data;
      if (refreshAuth) _refresh++;
    });
  }

  Future<void> _add() async {
    if (_creating) return;
    final generation = _generation;
    final label = await _askLabel(context);
    if (!mounted || generation != _generation || label == null || _creating) {
      return;
    }
    setState(() {
      _creating = true;
      _createError = null;
    });
    final result = await _request(
      () => widget._repo.createAccount(widget.serverAddress, label),
    );
    if (!mounted || generation != _generation) return;
    if (!result.ok) setState(() => _createError = result.error);
    await _list();
    if (mounted && generation == _generation) setState(() => _creating = false);
  }

  @override
  Widget build(BuildContext context) {
    if (kIsWeb || (_supported != true && _loadError == null)) {
      return const SizedBox.shrink();
    }
    final scheme = context.scheme;
    final theme = Theme.of(context).textTheme;
    final prefix = '${widget.provider.name}-sandbox';
    return _resize(
      context,
      child: Column(
        key: Key('$prefix-section'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 20),
          const Divider(height: 1, thickness: 0.8),
          const SizedBox(height: 16),
          Wrap(
            spacing: 12,
            runSpacing: 8,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                'Tài khoản sandbox',
                style: theme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: scheme.primary,
                ),
              ),
              if (_supported == true)
                FilledButton.tonalIcon(
                  key: Key('$prefix-add-button'),
                  onPressed: _loading || _creating || _loadError != null
                      ? null
                      : _add,
                  icon: _creating
                      ? const ThrottledSpinner()
                      : const Icon(Icons.add_rounded, size: 18),
                  label: Text(
                    _creating ? 'Đang tạo…' : 'Thêm tài khoản sandbox',
                  ),
                ),
            ],
          ),
          if (_loading) const _Progress('Đang kiểm tra tài khoản sandbox…'),
          if (_loadError != null) ...[
            Text(
              _loadError!,
              style: theme.bodySmall?.copyWith(color: scheme.error),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton(
                onPressed: reload,
                child: const Text('Thử lại'),
              ),
            ),
          ],
          if (_createError != null)
            Text(
              _createError!,
              style: theme.bodySmall?.copyWith(color: scheme.error),
            ),
          if (_accounts?.isEmpty == true)
            _Surface(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Chưa có tài khoản sandbox nào.',
                    style: theme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Thêm tài khoản để chạy nhiều tài khoản ${widget._name} độc lập và dùng chung thư mục dự án.',
                    style: theme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          for (final account in _accounts ?? const <CliSandboxAccount>[])
            _AccountCard(
              key: ValueKey((
                _generation,
                account.id,
                widget.claudeAuth,
                widget.codexAuth,
                widget.quotaRepository,
              )),
              section: widget,
              account: account,
              refresh: _refresh,
              reconcile: _list,
            ),
        ],
      ),
    );
  }
}

Future<String?> _askLabel(BuildContext context, [String? current]) {
  final form = GlobalKey<FormState>();
  var label = current ?? '';
  return showDialog<String>(
    context: context,
    builder: (ctx) {
      void submit() {
        if (form.currentState!.validate()) Navigator.pop(ctx, label.trim());
      }

      return AlertDialog(
        title: Text(
          current == null
              ? 'Thêm tài khoản sandbox'
              : 'Đổi tên tài khoản sandbox',
        ),
        content: Form(
          key: form,
          child: TextFormField(
            initialValue: current,
            autofocus: true,
            maxLength: 60,
            decoration: const InputDecoration(
              labelText: 'Tên tài khoản',
              border: OutlineInputBorder(),
            ),
            onChanged: (value) => label = value,
            onFieldSubmitted: (_) => submit(),
            validator: (value) {
              final name = value?.trim() ?? '';
              if (name.isEmpty) return 'Tên tài khoản không được để trống';
              if (name.runes.length > 60) {
                return 'Tên tài khoản quá dài (tối đa 60 ký tự)';
              }
              if (name.runes.any((r) => r < 32 || r == 127)) {
                return 'Tên tài khoản chứa ký tự không hợp lệ';
              }
              return null;
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Hủy'),
          ),
          FilledButton(
            onPressed: submit,
            child: Text(current == null ? 'Tạo' : 'Lưu'),
          ),
        ],
      );
    },
  );
}

class _Surface extends StatelessWidget {
  const _Surface({required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 10),
    child: Material(
      color: context.scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: context.scheme.outlineVariant),
      ),
      child: Padding(padding: const EdgeInsets.all(14), child: child),
    ),
  );
}

class _Progress extends StatelessWidget {
  const _Progress(this.label);
  final String label;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 10),
    child: Row(
      children: [
        const ThrottledSpinner(),
        const SizedBox(width: 8),
        Expanded(
          child: Text(label, style: Theme.of(context).textTheme.bodySmall),
        ),
      ],
    ),
  );
}

class _Login {
  _Login.claude(ClaudeAuthState state)
    : id = state.accountId,
      ok = state.ok,
      loggedIn = state.loggedIn,
      email = state.email,
      plan = state.subscriptionType,
      url = state.loginUrl,
      waiting = state.awaitingCode,
      verifying = state.verifying,
      error = state.error;
  _Login.codex(CodexAuthState state)
    : id = state.accountId,
      ok = state.ok,
      loggedIn = state.loggedIn,
      email = state.email,
      plan = state.planType,
      url = state.loginUrl,
      waiting = state.awaitingLogin,
      verifying = false,
      error = state.error;

  final String id, email, plan, url, error;
  final bool ok, loggedIn, waiting, verifying;
}

enum _Command { start, submit, cancel, logout }

class _AccountCard extends StatefulWidget {
  const _AccountCard({
    super.key,
    required this.section,
    required this.account,
    required this.refresh,
    required this.reconcile,
  });
  final CliSandboxSection section;
  final CliSandboxAccount account;
  final int refresh;
  final Future<void> Function() reconcile;

  @override
  State<_AccountCard> createState() => _AccountCardState();
}

class _AccountCardState extends State<_AccountCard> {
  CliSandboxSection get _section => widget.section;
  CliSandboxAccount get _account => widget.account;
  String get _id => _account.id;
  String get _address => _section.serverAddress;
  String get _scope => _section.provider.apiSegment;
  ClaudeSandboxAuthRepository get _claude =>
      _section.claudeAuth ?? AppDependencies.claudeAuth;
  CodexSandboxAuthRepository get _codex =>
      _section.codexAuth ?? AppDependencies.codexAuth;
  QuotaRepository get _quotaRepo =>
      _section.quotaRepository ?? AppDependencies.quota;

  final _code = TextEditingController();
  StreamSubscription<_Login>? _events;
  StreamSubscription<QuotaAccountUpdate>? _quotaEvents;
  Timer? _verificationDeadline;
  int _authSeq = 0;
  int _quotaSeq = 0;
  _Login? _login;
  QuotaReport? _quota;
  String? _busy;
  String? _error;
  bool _checking = true;
  bool get _loggedIn => _login?.loggedIn ?? _account.loggedIn;
  bool get _verifying =>
      _login?.verifying == true && _verificationDeadline?.isActive == true;
  bool get _locked => _busy != null || _verifying;

  @override
  void initState() {
    super.initState();
    final stream = _section._claude
        ? _claude.updatesFor(_id).map(_Login.claude)
        : _codex.updatesFor(_id).map(_Login.codex);
    _events = stream.listen((event) {
      if (!mounted || event.id != _id) return;
      _authSeq++;
      final changed = _loggedIn != event.loggedIn;
      _apply(event);
      if (changed && _busy == null) widget.reconcile();
    });
    final quota = _quotaRepo;
    if (quota is QuotaAccountRepository) {
      _quotaEvents = quota.accountUpdates.listen((update) {
        if (!mounted ||
            !_loggedIn ||
            update.accountId != _id ||
            update.provider != _scope) {
          return;
        }
        _quotaSeq++;
        setState(() => _quota = update.report);
      });
    }
    _checkStatus();
  }

  @override
  void didUpdateWidget(_AccountCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.refresh != oldWidget.refresh && _busy == null) {
      _checkStatus();
    }
  }

  @override
  void dispose() {
    _verificationDeadline?.cancel();
    _events?.cancel();
    _quotaEvents?.cancel();
    _code.dispose();
    super.dispose();
  }

  Future<void> _refreshQuota() async {
    final repo = _quotaRepo;
    if (repo is! QuotaAccountRepository || !_loggedIn) return;
    final seq = ++_quotaSeq;
    setState(
      () => _quota = QuotaReport(
        provider: _scope,
        groups: _quota?.groups ?? const [],
        loading: true,
      ),
    );
    QuotaReport? report;
    try {
      report = await repo
          .fetchProviderForAccount(_address, _scope, _id)
          .timeout(_timeout);
    } catch (_) {
      report = null;
    }
    if (!mounted || seq != _quotaSeq || !_loggedIn) return;
    setState(
      () => _quota =
          report ??
          QuotaReport.missing(_scope, 'Không tải được quota. Hãy thử lại.'),
    );
  }

  void _apply(
    _Login value, {
    bool preserveError = false,
    bool refreshQuota = false,
  }) {
    if (value.id != _id) return;
    final changed = _loggedIn != value.loggedIn || _login?.email != value.email;
    if (value.url != _login?.url || value.loggedIn) _code.clear();
    setState(() {
      _checking = false;
      _login = value;
      if (!preserveError) _error = value.error.isEmpty ? null : value.error;
      if (!value.loggedIn) {
        _quotaSeq++;
        _quota = null;
      }
    });
    if (value.loggedIn && (changed || refreshQuota || _quota == null)) {
      _refreshQuota();
    }
    if (!value.verifying) {
      _verificationDeadline?.cancel();
      _verificationDeadline = null;
    } else {
      // Claude trả ack trước khi trao đổi mã xong. Đối soát một lần
      // nếu mất sự kiện kết thúc sau thời hạn xác thực của CLI.
      _verificationDeadline ??= Timer(const Duration(seconds: 100), () {
        setState(() {
          _error = 'Xác thực quá lâu. Hãy kiểm tra lại tài khoản.';
        });
        widget.reconcile();
        _checkStatus(preserveError: true);
      });
    }
  }

  Future<_Login> _status() async {
    if (_section._claude) {
      return _Login.claude(await _claude.fetchStatusFor(_id));
    }
    final state = await _codex.fetchStatusRestFor(_address, _id);
    return _Login.codex(state ?? await _codex.fetchStatusFor(_id));
  }

  Future<void> _checkStatus({bool preserveError = false}) async {
    final seq = ++_authSeq;
    String? error;
    try {
      final result = await _status().timeout(_timeout);
      if (!mounted || seq != _authSeq) return;
      if (result.id == _id && result.ok) {
        _apply(
          result,
          preserveError: preserveError,
          refreshQuota: !preserveError,
        );
        return;
      }
      error = result.error.isEmpty
          ? 'Không xác định được trạng thái đăng nhập.'
          : result.error;
    } on TimeoutException {
      error = _late;
    } catch (_) {
      error = _offline;
    }
    if (!mounted || seq != _authSeq) return;
    setState(() {
      _checking = false;
      if (!preserveError || _error == null) _error = error;
    });
  }

  Future<_Login> _send(_Command command) async {
    if (_section._claude) {
      return _Login.claude(await switch (command) {
        _Command.start => _claude.startLoginFor(_id),
        _Command.submit => _claude.submitCodeFor(_id, _code.text.trim()),
        _Command.cancel => _claude.cancelLoginFor(_id),
        _Command.logout => _claude.logoutFor(_id),
      });
    }
    return _Login.codex(await switch (command) {
      _Command.start => _codex.startLoginFor(_id),
      _Command.cancel => _codex.cancelLoginFor(_id),
      _Command.logout => _codex.logoutFor(_id),
      _Command.submit => throw StateError('Codex xác thực trên trình duyệt'),
    });
  }

  Future<void> _auth(_Command command) async {
    if (_locked) return;
    if (command == _Command.submit && _code.text.trim().isEmpty) {
      setState(() => _error = 'Hãy dán mã xác thực vào ô bên dưới');
      return;
    }
    final seq = ++_authSeq;
    setState(() {
      _checking = false;
      _busy = switch (command) {
        _Command.start => 'Đang tạo link đăng nhập…',
        _Command.submit => 'Đang gửi mã…',
        _Command.cancel => 'Đang hủy đăng nhập…',
        _Command.logout => 'Đang đăng xuất…',
      };
      _error = null;
    });
    String? error;
    try {
      final result = await _send(command).timeout(const Duration(seconds: 60));
      if (!mounted) return;
      if (!result.ok || result.id != _id) {
        error = result.error.isEmpty
            ? 'Không xác nhận được thao tác đăng nhập.'
            : result.error;
        if (!_section._claude &&
            error.contains('1455') &&
            !error.contains('Đang có phiên đăng nhập khác')) {
          error = 'Đang có phiên đăng nhập khác. Hãy hoàn tất hoặc hủy phiên đó trước.';
        }
      } else if (seq == _authSeq) {
        // Không để ack đến trễ ghi đè event mới hơn của cùng tài khoản.
        _apply(result);
      }
    } on TimeoutException {
      error = _late;
    } catch (_) {
      error = _offline;
    }
    if (!mounted) return;
    setState(() {
      _busy = null;
      if (error != null) _error = error;
    });
    await Future.wait([widget.reconcile(), _checkStatus(preserveError: true)]);
  }

  Future<void> _write<T>(
    String label,
    Future<CliSandboxResult<T>> Function() send,
  ) async {
    if (_locked) return;
    setState(() {
      _busy = label;
      _error = null;
    });
    final result = await _request(send);
    if (!mounted) return;
    if (!result.ok) setState(() => _error = result.error);
    await widget.reconcile();
    if (mounted) setState(() => _busy = null);
  }

  Future<void> _rename() async {
    final label = await _askLabel(context, _account.label);
    if (!mounted || label == null || label == _account.label) return;
    await _write(
      'Đang đổi tên…',
      () => _section._repo.renameAccount(_address, _id, label),
    );
  }

  Future<void> _confirm({required bool delete}) async {
    final action = delete ? 'Xóa' : 'Đăng xuất';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('$action tài khoản sandbox?'),
        content: Text(
          delete
              ? 'Tiến trình ${_section._name} của “${_account.label}” sẽ dừng. Toàn bộ dữ liệu riêng trong sandbox này sẽ bị xóa vĩnh viễn. Tệp dự án và tài khoản chính vẫn được giữ.'
              : '“${_account.label}” sẽ đăng xuất khỏi sandbox. Tài khoản chính và các sandbox khác không bị ảnh hưởng.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Hủy'),
          ),
          FilledButton(
            style: delete
                ? FilledButton.styleFrom(
                    backgroundColor: context.scheme.error,
                    foregroundColor: context.scheme.onError,
                  )
                : null,
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(delete ? 'Xóa tài khoản' : action),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    if (delete) {
      await _write(
        'Đang xóa…',
        () => _section._repo.deleteAccount(_address, _id),
      );
    } else {
      await _auth(_Command.logout);
    }
  }

  Widget _sharing({required bool git}) {
    final name = git ? 'Git' : 'SSH';
    final text = Theme.of(context).textTheme;
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                git
                    ? 'Dùng thông tin Git của máy (chỉ đọc)'
                    : 'Dùng khóa SSH của máy (chỉ đọc)',
                style: text.labelMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
              Text(
                git
                    ? 'Agent có thể đọc thông tin xác thực trong ~/.git-credentials và ~/.config/git.'
                    : 'Agent có thể đọc khóa trong ~/.ssh và dùng khóa đã nạp vào SSH agent.',
                style: text.bodySmall?.copyWith(
                  color: context.scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        Switch(
          key: Key('$_scope-sandbox-share-${name.toLowerCase()}-$_id'),
          value: git ? _account.shareGit : _account.shareSsh,
          onChanged: _locked
              ? null
              : (value) => _write(
                  'Đang ${value ? 'bật' : 'tắt'} chia sẻ $name…',
                  () => _section._repo.setSharing(
                    _address,
                    _id,
                    shareGit: git ? value : null,
                    shareSsh: git ? null : value,
                  ),
                ),
        ),
      ],
    );
  }

  Widget _badge(String label, Color color) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
    decoration: BoxDecoration(
      color: MediaQuery.highContrastOf(context)
          ? context.scheme.surfaceContainerHighest
          : color.withAlpha(24),
      borderRadius: BorderRadius.circular(6),
    ),
    child: Text(
      label,
      style: Theme.of(context).textTheme.labelSmall
          ?.copyWith(color: color, fontWeight: FontWeight.w600),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final text = Theme.of(context).textTheme;
    final login = _login;
    final waiting = !_loggedIn && login?.waiting == true;
    final color = _loggedIn
        ? status.success
        : waiting
        ? scheme.primary
        : status.warning;
    final email = login?.email ?? _account.email;
    final plan = login?.plan ?? _account.plan;
    final busy =
        _busy ??
        (_verifying
            ? 'Đang xác thực…'
            : _checking
            ? 'Đang kiểm tra đăng nhập…'
            : null);
    return _Surface(
      child: _resize(
        context,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  _loggedIn
                      ? Icons.verified_user_rounded
                      : waiting
                      ? Icons.hourglass_top_rounded
                      : Icons.lock_open_rounded,
                  color: color,
                  size: 20,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        children: [
                          Text(
                            _account.label,
                            style: text.titleSmall?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          if (_loggedIn && plan.isNotEmpty)
                            _badge(plan.toUpperCase(), scheme.primary),
                        ],
                      ),
                      if (_loggedIn && email.isNotEmpty)
                        Text(email, style: text.bodySmall),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          _badge(
                            _loggedIn
                                ? 'Đã đăng nhập'
                                : waiting
                                ? 'Đang đăng nhập'
                                : 'Chưa đăng nhập',
                            color,
                          ),
                          _badge(
                            '${_section._name} ${_account.processRunning ? 'đang chạy' : 'chưa chạy'}',
                            _account.processRunning
                                ? status.success
                                : scheme.onSurfaceVariant,
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (busy != null) _Progress(busy),
            if (_loggedIn && _quota != null)
              AccountQuotaBlock(
                report: _quota!,
                onRefresh: _locked ? null : _refreshQuota,
              ),
            if (waiting) ...[
              const Divider(height: 24),
              AccountLoginPanel(
                id: '$_scope-sandbox-$_id',
                url: login!.url,
                busy: _locked,
                codeController: _section._claude ? _code : null,
                onSubmit: _section._claude
                    ? () => _auth(_Command.submit)
                    : null,
                onCancel: () => _auth(_Command.cancel),
              ),
            ],
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Text(
                  _error!,
                  style: text.bodySmall?.copyWith(color: scheme.error),
                ),
              ),
            const Divider(height: 20),
            _sharing(git: true),
            const SizedBox(height: 6),
            _sharing(git: false),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (!_loggedIn && !waiting)
                  FilledButton.tonalIcon(
                    onPressed: _locked ? null : () => _auth(_Command.start),
                    icon: const Icon(Icons.login_rounded, size: 16),
                    label: const Text('Đăng nhập'),
                  ),
                if (_loggedIn)
                  OutlinedButton.icon(
                    onPressed: _locked ? null : () => _confirm(delete: false),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: scheme.error,
                    ),
                    icon: const Icon(Icons.logout_rounded, size: 16),
                    label: const Text('Đăng xuất'),
                  ),
                OutlinedButton.icon(
                  onPressed: _locked ? null : _rename,
                  icon: const Icon(Icons.edit_rounded, size: 16),
                  label: const Text('Đổi tên'),
                ),
                TextButton.icon(
                  onPressed: _locked ? null : () => _confirm(delete: true),
                  style: TextButton.styleFrom(foregroundColor: scheme.error),
                  icon: const Icon(Icons.delete_outline_rounded, size: 16),
                  label: const Text('Xóa'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
