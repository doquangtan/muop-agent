import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/agy_auth/data/agy_sandbox_repository.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_auth_entities.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_sandbox_entities.dart';
import 'package:muop_agent/features/agy_auth/presentation/agy_login_panel.dart';
import 'package:muop_agent/features/chat/presentation/quota_detail_sheet.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Mục "Tài khoản sandbox" trong cột Antigravity của màn Tài khoản.
///
/// Quản lý các tài khoản agy chạy độc lập trong `bwrap` (thêm, đổi tên, xóa, đăng nhập/đăng xuất,
/// trạng thái hub và quota riêng). Ẩn hoàn toàn nếu máy chủ không phải Linux.
class AgySandboxSection extends StatefulWidget {
  const AgySandboxSection({
    super.key,
    required this.serverAddress,
    this.repository,
  });

  final String serverAddress;

  /// Mặc định dùng repository gắn với socket toàn cục; test có thể truyền bản giả.
  final AgySandboxRepository? repository;

  @override
  State<AgySandboxSection> createState() => AgySandboxSectionState();
}

class AgySandboxSectionState extends State<AgySandboxSection> {
  AgySandboxRepository? _defaultRepo;

  AgySandboxRepository get _repo =>
      widget.repository ??
      (_defaultRepo ??= AgySandboxRepositoryImpl(AppDependencies.socket));

  AgySandboxAvailability? _availability;
  List<AgySandboxAccount> _accounts = const [];
  final Map<String, AgyAuthState> _authStates = {};
  final Map<String, QuotaReport> _quotas = {};
  final Map<String, int> _quotaReqSeq = {};
  final Map<String, String> _accountBusy = {};
  final Map<String, _SandboxSharingOption> _sharingBusy = {};
  final Map<String, String> _accountErrors = {};

  bool _loading = true;
  bool _creating = false;
  String? _loadError;
  String? _sectionError;
  int _reloadSeq = 0;

  StreamSubscription<AgySandboxAuthUpdate>? _authSub;
  StreamSubscription<void>? _reconnectSub;

  @override
  void initState() {
    super.initState();
    _subscribe();
    _reload();
  }

  @override
  void didUpdateWidget(covariant AgySandboxSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.repository != widget.repository) {
      _subscribe();
      _reload();
    } else if (oldWidget.serverAddress != widget.serverAddress) {
      _reload();
    }
  }

  @override
  void dispose() {
    _authSub?.cancel();
    _reconnectSub?.cancel();
    super.dispose();
  }

  void _subscribe() {
    _authSub?.cancel();
    _reconnectSub?.cancel();
    _authSub = _repo.authUpdates.listen(_onSocketAuthUpdate);
    _reconnectSub = _repo.reconnectEvents.listen((_) {
      if (mounted) unawaited(_reload(silent: true));
    });
  }

  /// Tải lại toàn bộ trạng thái sandbox (nút làm mới của màn Tài khoản).
  Future<void> reload() => _reload();

  /// Làm mới quota của các tài khoản sandbox đang đăng nhập (khi server phát `quotas:update`).
  void refreshQuotasIfLoggedIn() {
    for (final account in _accounts) {
      if (_isLoggedIn(account)) {
        unawaited(_refreshQuota(account.id));
      }
    }
  }

  bool _isLoggedIn(AgySandboxAccount account) {
    final auth = _authStates[account.id];
    if (auth != null && auth.ok) return auth.loggedIn;
    return account.loggedIn;
  }

  bool _isAccountBusy(String accountId) => _accountBusy.containsKey(accountId);

  Future<void> _reload({bool silent = false}) async {
    final seq = ++_reloadSeq;
    if (!silent) {
      setState(() {
        _loading = true;
        _loadError = null;
        _sectionError = null;
      });
    }

    final availRes = await _repo.fetchAvailability(widget.serverAddress);
    if (!mounted || seq != _reloadSeq) return;

    if (!availRes.ok || availRes.data == null) {
      setState(() {
        _loading = false;
        _loadError = availRes.error.isNotEmpty
            ? availRes.error
            : 'Không kiểm tra được trạng thái tài khoản sandbox';
      });
      return;
    }

    final availability = availRes.data!;
    if (!availability.supported) {
      setState(() {
        _loading = false;
        _availability = availability;
        _loadError = null;
        _accounts = const [];
      });
      return;
    }

    final listRes = await _repo.listAccounts(widget.serverAddress);
    if (!mounted || seq != _reloadSeq) return;

    if (!listRes.ok || listRes.data == null) {
      setState(() {
        _loading = false;
        _availability = availability;
        _loadError = listRes.error.isNotEmpty
            ? listRes.error
            : 'Không tải được danh sách tài khoản sandbox';
      });
      return;
    }

    final accounts = listRes.data!;
    // Đối soát trạng thái đăng nhập đang chờ (nếu mở lại màn khi phiên đăng nhập chưa xong)
    final authEntries = await Future.wait(
      accounts.map((acc) async {
        final state = await _repo.fetchAuthStatus(widget.serverAddress, acc.id);
        return MapEntry(acc.id, state);
      }),
    );
    if (!mounted || seq != _reloadSeq) return;

    final validIds = accounts.map((a) => a.id).toSet();
    setState(() {
      _loading = false;
      _availability = availability;
      _loadError = null;
      _accounts = accounts;
      _authStates.removeWhere((id, _) => !validIds.contains(id));
      _quotas.removeWhere((id, _) => !validIds.contains(id));
      _accountErrors.removeWhere((id, _) => !validIds.contains(id));
      _sharingBusy.removeWhere((id, _) => !validIds.contains(id));
      for (final entry in authEntries) {
        if (entry.value.ok || entry.value.loginFlowActive) {
          _authStates[entry.key] = entry.value;
        }
      }
    });

    for (final account in accounts) {
      if (_isLoggedIn(account)) {
        unawaited(_refreshQuota(account.id));
      } else {
        _quotas.remove(account.id);
      }
    }
  }

  /// Đối soát danh sách tài khoản từ server (`GET /api/agy/sandbox/accounts`) sau thao tác.
  Future<void> _reconcileAccounts({
    bool fetchMissingAuth = false,
    bool preserveSectionError = false,
  }) async {
    final listRes = await _repo.listAccounts(widget.serverAddress);
    if (!mounted) return;
    if (!listRes.ok || listRes.data == null) {
      if (!preserveSectionError && _sectionError == null) {
        setState(() {
          _sectionError = listRes.error.isNotEmpty
              ? listRes.error
              : 'Không đối soát được danh sách tài khoản sandbox';
        });
      }
      return;
    }

    final accounts = listRes.data!;
    final validIds = accounts.map((a) => a.id).toSet();
    final newlyAdded = fetchMissingAuth
        ? accounts.where((a) => !_authStates.containsKey(a.id)).toList()
        : const <AgySandboxAccount>[];

    final newAuths = newlyAdded.isEmpty
        ? const <MapEntry<String, AgyAuthState>>[]
        : await Future.wait(
            newlyAdded.map((acc) async {
              final state = await _repo.fetchAuthStatus(
                widget.serverAddress,
                acc.id,
              );
              return MapEntry(acc.id, state);
            }),
          );
    if (!mounted) return;

    setState(() {
      _accounts = accounts;
      _authStates.removeWhere((id, _) => !validIds.contains(id));
      _quotas.removeWhere((id, _) => !validIds.contains(id));
      _accountErrors.removeWhere((id, _) => !validIds.contains(id));
      _sharingBusy.removeWhere((id, _) => !validIds.contains(id));
      for (final entry in newAuths) {
        if (entry.value.ok || entry.value.loginFlowActive) {
          _authStates[entry.key] = entry.value;
        }
      }
    });

    for (final account in accounts) {
      if (_isLoggedIn(account) && !_quotas.containsKey(account.id)) {
        unawaited(_refreshQuota(account.id));
      } else if (!_isLoggedIn(account)) {
        if (_quotas.containsKey(account.id)) {
          setState(() => _quotas.remove(account.id));
        }
      }
    }
  }

  /// Đối soát trạng thái đăng nhập thật của một tài khoản (`GET .../auth/status`).
  Future<void> _reconcileAuth(
    String accountId, {
    bool preserveError = false,
    bool alsoSyncAccounts = false,
  }) async {
    final prevLoggedIn = _accounts
        .where((a) => a.id == accountId)
        .map(_isLoggedIn)
        .firstOrNull ??
        false;
    final actual = await _repo.fetchAuthStatus(widget.serverAddress, accountId);
    if (!mounted) return;

    final prevError = _accountErrors[accountId];
    if (actual.ok || actual.loginFlowActive) {
      setState(() {
        _authStates[accountId] = actual.ok ? actual : actual.displayed;
        if (!preserveError || actual.loggedIn) {
          _accountErrors.remove(accountId);
        } else if (prevError != null) {
          _accountErrors[accountId] = prevError;
        }
      });
    }

    final nowLoggedIn = actual.ok ? actual.loggedIn : prevLoggedIn;
    if (alsoSyncAccounts || nowLoggedIn != prevLoggedIn) {
      await _reconcileAccounts();
    }
    if (!mounted) return;
    if (nowLoggedIn && !prevLoggedIn) {
      unawaited(_refreshQuota(accountId));
    } else if (!nowLoggedIn && prevLoggedIn) {
      _quotaReqSeq[accountId] = (_quotaReqSeq[accountId] ?? 0) + 1;
      setState(() => _quotas.remove(accountId));
    }
  }

  void _onSocketAuthUpdate(AgySandboxAuthUpdate update) {
    if (!mounted) return;
    final account = _accounts
        .where((a) => a.id == update.accountId)
        .firstOrNull;
    if (account == null) {
      if (_availability?.supported == true) {
        unawaited(_reconcileAccounts(fetchMissingAuth: true));
      }
      return;
    }

    final wasLoggedIn = _isLoggedIn(account);
    _applyAuthState(update.accountId, update.state);
    final nowLoggedIn = _isLoggedIn(account);

    if (wasLoggedIn && !nowLoggedIn) {
      _quotaReqSeq[update.accountId] =
          (_quotaReqSeq[update.accountId] ?? 0) + 1;
      setState(() => _quotas.remove(update.accountId));
      unawaited(_reconcileAccounts());
    } else if (!wasLoggedIn && nowLoggedIn) {
      unawaited(_reconcileAccounts());
      unawaited(_refreshQuota(update.accountId));
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text('Đã đăng nhập tài khoản sandbox "${account.label}"'),
        ),
      );
    } else if (update.state.ok && nowLoggedIn) {
      unawaited(_reconcileAccounts());
    }
  }

  void _applyAuthState(
    String accountId,
    AgyAuthState res, {
    String fallbackError = 'Thao tác thất bại',
  }) {
    if (!mounted) return;
    setState(() {
      if (res.ok) {
        _authStates[accountId] = res;
        _accountErrors.remove(accountId);
      } else {
        // Giữ bước và link đang có khi lỗi nhập mã; lỗi hiển thị trong banner của dòng.
        _authStates[accountId] = res.displayed;
        _accountErrors[accountId] =
            res.error.isEmpty ? fallbackError : res.error;
      }
    });
  }

  Future<void> _refreshQuota(String accountId) async {
    final account = _accounts.where((a) => a.id == accountId).firstOrNull;
    if (account == null || !_isLoggedIn(account)) return;

    final seq = (_quotaReqSeq[accountId] ?? 0) + 1;
    _quotaReqSeq[accountId] = seq;
    final prev = _quotas[accountId];
    setState(() {
      _quotas[accountId] = prev != null && prev.hasData
          ? QuotaReport(
              provider: kQuotaProviderAgy,
              groups: prev.groups,
              loading: true,
            )
          : QuotaReport.loading(kQuotaProviderAgy);
    });

    QuotaReport? report;
    try {
      report = await _repo.fetchQuota(widget.serverAddress, accountId);
    } catch (_) {
      report = null;
    }
    if (!mounted || _quotaReqSeq[accountId] != seq) return;

    final current = _accounts.where((a) => a.id == accountId).firstOrNull;
    if (current == null || !_isLoggedIn(current)) {
      setState(() => _quotas.remove(accountId));
      return;
    }

    setState(() {
      _quotas[accountId] =
          report ??
          QuotaReport.missing(
            kQuotaProviderAgy,
            'Chưa có dữ liệu quota cho tài khoản này',
          );
    });
  }

  Future<void> _onAddPressed() async {
    if (_creating || _loading || _availability?.supported != true) return;
    final label = await showDialog<String>(
      context: context,
      builder: (ctx) => const _SandboxLabelDialog(
        title: 'Thêm tài khoản sandbox',
        confirmLabel: 'Tạo',
        hintText: 'Ví dụ: Công việc, Tài khoản phụ…',
      ),
    );
    if (label == null || label.isEmpty || !mounted) return;

    setState(() {
      _creating = true;
      _sectionError = null;
    });

    try {
      final res = await _repo.createAccount(widget.serverAddress, label);
      if (!mounted) return;
      if (!res.ok) {
        setState(() {
          _sectionError = res.error.isNotEmpty
              ? res.error
              : 'Không tạo được tài khoản sandbox';
        });
      }
      await _reconcileAccounts(
        fetchMissingAuth: true,
        preserveSectionError: !res.ok,
      );
      if (!mounted) return;
      if (res.ok && res.data != null) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text('Đã tạo tài khoản sandbox "${res.data!.label}"'),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _creating = false);
      }
    }
  }

  Future<void> _onRenamePressed(AgySandboxAccount account) async {
    if (_isAccountBusy(account.id)) return;
    final newLabel = await showDialog<String>(
      context: context,
      builder: (ctx) => _SandboxLabelDialog(
        title: 'Đổi tên tài khoản sandbox',
        confirmLabel: 'Lưu',
        initialValue: account.label,
        hintText: 'Nhập tên mới cho tài khoản',
      ),
    );
    if (newLabel == null || newLabel.isEmpty || newLabel == account.label) {
      return;
    }
    if (!mounted) return;

    setState(() {
      _accountBusy[account.id] = 'Đang đổi tên…';
      _accountErrors.remove(account.id);
    });

    try {
      final res = await _repo.renameAccount(
        widget.serverAddress,
        account.id,
        newLabel,
      );
      if (!mounted) return;
      if (!res.ok) {
        setState(() {
          _accountErrors[account.id] = res.error.isNotEmpty
              ? res.error
              : 'Không đổi tên được tài khoản sandbox';
        });
      }
      await _reconcileAccounts(preserveSectionError: true);
      if (!mounted) return;
      if (res.ok) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('Đã đổi tên tài khoản sandbox')),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _accountBusy.remove(account.id));
      }
    }
  }

  Future<void> _onToggleSharing(
    AgySandboxAccount account, {
    bool? shareGit,
    bool? shareSsh,
  }) async {
    if (_isAccountBusy(account.id)) return;
    final isGit = shareGit != null;
    final nextValue = shareGit ?? shareSsh ?? false;
    final busyText = isGit
        ? (nextValue ? 'Đang bật chia sẻ Git…' : 'Đang tắt chia sẻ Git…')
        : (nextValue ? 'Đang bật chia sẻ SSH…' : 'Đang tắt chia sẻ SSH…');

    setState(() {
      _accountBusy[account.id] = busyText;
      _sharingBusy[account.id] =
          isGit ? _SandboxSharingOption.git : _SandboxSharingOption.ssh;
      _accountErrors.remove(account.id);
    });

    try {
      final res = await _repo.setSharing(
        widget.serverAddress,
        account.id,
        shareGit: shareGit,
        shareSsh: shareSsh,
      );
      if (!mounted) return;
      if (!res.ok) {
        setState(() {
          _accountErrors[account.id] = res.error.isNotEmpty
              ? res.error
              : 'Không cập nhật được chia sẻ git/ssh';
        });
      } else if (res.data != null) {
        setState(() {
          _accounts = [
            for (final item in _accounts)
              item.id == account.id ? res.data! : item,
          ];
        });
      }
      await _reconcileAccounts(preserveSectionError: true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _accountErrors[account.id] =
              'Không cập nhật được chia sẻ git/ssh: $e';
        });
      }
      await _reconcileAccounts(preserveSectionError: true);
    } finally {
      if (mounted) {
        setState(() {
          _accountBusy.remove(account.id);
          _sharingBusy.remove(account.id);
        });
      }
    }
  }

  Future<void> _onDeletePressed(AgySandboxAccount account) async {
    if (_isAccountBusy(account.id)) return;
    final scheme = context.scheme;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Xóa tài khoản sandbox?'),
        content: Text(
          'Tài khoản "${account.label}" và toàn bộ dữ liệu riêng trong sandbox '
          '(thư mục profile, phiên đăng nhập, bộ nhớ đệm và cấu hình agy riêng) '
          'sẽ bị xóa vĩnh viễn và hub của tài khoản sẽ bị dừng.\n\n'
          'Thao tác này không ảnh hưởng tới tài khoản chính hay tệp mã nguồn trong thư mục project.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Hủy'),
          ),
          FilledButton(
            key: const Key('sandbox-delete-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: scheme.error,
              foregroundColor: scheme.onError,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Xóa tài khoản'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _accountBusy[account.id] = 'Đang xóa…';
      _accountErrors.remove(account.id);
      _sectionError = null;
    });

    try {
      final res = await _repo.deleteAccount(widget.serverAddress, account.id);
      if (!mounted) return;
      await _reconcileAccounts(preserveSectionError: !res.ok);
      if (!mounted) return;
      if (!res.ok) {
        final msg = res.error.isNotEmpty
            ? res.error
            : 'Không xóa được tài khoản sandbox';
        final stillExists = _accounts.any((a) => a.id == account.id);
        setState(() {
          if (stillExists) {
            _accountErrors[account.id] = msg;
          } else {
            _sectionError = msg;
          }
        });
      } else {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text('Đã xóa tài khoản sandbox "${account.label}"'),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _accountBusy.remove(account.id));
      }
    }
  }

  Future<void> _startLogin(String accountId) async {
    if (_isAccountBusy(accountId)) return;
    setState(() {
      _accountBusy[accountId] = 'Đang bắt đầu đăng nhập…';
      _accountErrors.remove(accountId);
    });

    try {
      final res = await _repo.startLogin(widget.serverAddress, accountId);
      if (!mounted) return;
      _applyAuthState(
        accountId,
        res,
        fallbackError: 'Không bắt đầu được đăng nhập sandbox',
      );
      await _reconcileAuth(accountId, preserveError: !res.ok);
    } finally {
      if (mounted) {
        setState(() => _accountBusy.remove(accountId));
      }
    }
  }

  Future<AgyAuthState> _submitCode(String accountId, String code) async {
    if (_isAccountBusy(accountId)) {
      return _authStates[accountId] ?? AgyAuthState.failure('Đang xử lý…');
    }
    setState(() {
      _accountBusy[accountId] = 'Đang xác nhận mã…';
      _accountErrors.remove(accountId);
    });

    try {
      final res = await _repo.submitCode(widget.serverAddress, accountId, code);
      if (!mounted) return res;
      _applyAuthState(
        accountId,
        res,
        fallbackError: 'Mã xác thực không hợp lệ',
      );
      await _reconcileAuth(accountId, preserveError: !res.ok);
      return res;
    } finally {
      if (mounted) {
        setState(() => _accountBusy.remove(accountId));
      }
    }
  }

  Future<void> _cancelLogin(String accountId) async {
    if (_isAccountBusy(accountId)) return;
    setState(() {
      _accountBusy[accountId] = 'Đang hủy đăng nhập…';
      _accountErrors.remove(accountId);
    });

    try {
      final res = await _repo.cancelLogin(widget.serverAddress, accountId);
      if (!mounted) return;
      _applyAuthState(
        accountId,
        res,
        fallbackError: 'Không hủy được phiên đăng nhập',
      );
      await _reconcileAuth(accountId, preserveError: !res.ok);
    } finally {
      if (mounted) {
        setState(() => _accountBusy.remove(accountId));
      }
    }
  }

  Future<void> _confirmLogout(AgySandboxAccount account) async {
    if (_isAccountBusy(account.id)) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Đăng xuất tài khoản sandbox?'),
        content: Text(
          'Tài khoản "${account.label}" sẽ mất đăng nhập trong sandbox. '
          'Các tài khoản sandbox khác và tài khoản chính không bị ảnh hưởng.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Hủy'),
          ),
          FilledButton(
            key: const Key('sandbox-logout-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Đăng xuất'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _accountBusy[account.id] = 'Đang đăng xuất…';
      _accountErrors.remove(account.id);
    });

    try {
      final res = await _repo.logout(widget.serverAddress, account.id);
      if (!mounted) return;
      _applyAuthState(
        account.id,
        res,
        fallbackError: 'Không đăng xuất được tài khoản sandbox',
      );
      await _reconcileAuth(
        account.id,
        preserveError: !res.ok,
        alsoSyncAccounts: true,
      );
    } finally {
      if (mounted) {
        setState(() => _accountBusy.remove(account.id));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final availability = _availability;
    if (!_loading && availability != null && availability.isNonLinuxServer) {
      return const SizedBox.shrink(key: Key('agy-sandbox-hidden-non-linux'));
    }

    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = reduceMotionOf(context);
    final animDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 220);
    final canAdd =
        !_loading &&
        !_creating &&
        _loadError == null &&
        availability?.supported == true;

    final Widget body;
    if (_loading) {
      body = Padding(
        key: const ValueKey('sandbox-loading'),
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Row(
          children: [
            const ThrottledSpinner(size: 18, strokeWidth: 2.2),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'Đang kiểm tra tài khoản sandbox…',
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      );
    } else if (_loadError != null) {
      body = _SandboxErrorCard(
        key: const ValueKey('sandbox-load-error'),
        message: _loadError!,
        onRetry: _reload,
      );
    } else if (availability != null && !availability.supported) {
      body = _SandboxUnsupportedCard(
        key: const ValueKey('sandbox-unsupported'),
        reason: availability.reason.trim().isNotEmpty
            ? availability.reason.trim()
            : 'Không tìm thấy bwrap. Cài gói bubblewrap rồi thử lại.',
      );
    } else if (_accounts.isEmpty) {
      body = _SandboxEmptyCard(key: const ValueKey('sandbox-empty'));
    } else {
      body = Column(
        key: ValueKey('sandbox-list-${_accounts.length}'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < _accounts.length; i++) ...[
            if (i > 0) const SizedBox(height: 10),
            _SandboxAccountCard(
              key: ValueKey('sandbox-account-${_accounts[i].id}'),
              account: _accounts[i],
              loggedIn: _isLoggedIn(_accounts[i]),
              authState: _authStates[_accounts[i].id],
              quota: _quotas[_accounts[i].id],
              busyLabel: _accountBusy[_accounts[i].id],
              sharingBusy: _sharingBusy[_accounts[i].id],
              error: _accountErrors[_accounts[i].id],
              reduceMotion: reduceMotion,
              animDuration: animDuration,
              onStartLogin: () => _startLogin(_accounts[i].id),
              onSubmitCode: (code) => _submitCode(_accounts[i].id, code),
              onCancelLogin: () => _cancelLogin(_accounts[i].id),
              onLogout: () => _confirmLogout(_accounts[i]),
              onRename: () => _onRenamePressed(_accounts[i]),
              onDelete: () => _onDeletePressed(_accounts[i]),
              onRefreshQuota: () => _refreshQuota(_accounts[i].id),
              onToggleShareGit: (v) =>
                  _onToggleSharing(_accounts[i], shareGit: v),
              onToggleShareSsh: (v) =>
                  _onToggleSharing(_accounts[i], shareSsh: v),
            ),
          ],
        ],
      );
    }

    return Padding(
      key: const Key('agy-sandbox-section'),
      padding: const EdgeInsets.only(top: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Divider(
            height: 1,
            thickness: 0.8,
            color: scheme.outlineVariant.withAlpha(140),
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 12,
            runSpacing: 8,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                'Tài khoản sandbox',
                style: textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: scheme.primary,
                ),
              ),
              FilledButton.tonalIcon(
                key: const Key('sandbox-add-button'),
                onPressed: canAdd ? _onAddPressed : null,
                icon: _creating
                    ? const ThrottledSpinner(size: 16, strokeWidth: 2)
                    : const Icon(Icons.add_rounded, size: 18),
                label: Text(_creating ? 'Đang tạo…' : 'Thêm tài khoản sandbox'),
              ),
            ],
          ),
          const SizedBox(height: 10),
          _AdaptiveAnimatedSection(
            reduceMotion: reduceMotion,
            duration: animDuration,
            child: body,
          ),
          _AdaptiveAnimatedSection(
            reduceMotion: reduceMotion,
            duration: animDuration,
            child: _sectionError != null
                ? Padding(
                    key: ValueKey('sandbox-section-err-$_sectionError'),
                    padding: const EdgeInsets.only(top: 10),
                    child: _SandboxErrorBanner(message: _sectionError!),
                  )
                : const SizedBox.shrink(
                    key: ValueKey('sandbox-section-err-none'),
                  ),
          ),
        ],
      ),
    );
  }
}

/// Chuyển trạng thái tại chỗ có `AnimatedSize` + `AnimatedSwitcher`, bỏ qua hoàn toàn animation
/// khi `reduceMotion` bật (tránh lỗi `RenderAnimatedSize` khi duration = 0).
class _AdaptiveAnimatedSection extends StatelessWidget {
  const _AdaptiveAnimatedSection({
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
      child: AnimatedSwitcher(
        duration: duration,
        switchInCurve: Curves.easeOutCubic,
        switchOutCurve: Curves.easeInCubic,
        child: child,
      ),
    );
  }
}

enum _SandboxSharingOption { git, ssh }

class _SandboxAccountCard extends StatelessWidget {
  const _SandboxAccountCard({
    super.key,
    required this.account,
    required this.loggedIn,
    required this.authState,
    required this.quota,
    required this.busyLabel,
    required this.sharingBusy,
    required this.error,
    required this.reduceMotion,
    required this.animDuration,
    required this.onStartLogin,
    required this.onSubmitCode,
    required this.onCancelLogin,
    required this.onLogout,
    required this.onRename,
    required this.onDelete,
    required this.onRefreshQuota,
    required this.onToggleShareGit,
    required this.onToggleShareSsh,
  });

  final AgySandboxAccount account;
  final bool loggedIn;
  final AgyAuthState? authState;
  final QuotaReport? quota;
  final String? busyLabel;
  final _SandboxSharingOption? sharingBusy;
  final String? error;
  final bool reduceMotion;
  final Duration animDuration;
  final VoidCallback onStartLogin;
  final Future<AgyAuthState> Function(String code) onSubmitCode;
  final VoidCallback onCancelLogin;
  final VoidCallback onLogout;
  final VoidCallback onRename;
  final VoidCallback onDelete;
  final VoidCallback onRefreshQuota;
  final ValueChanged<bool> onToggleShareGit;
  final ValueChanged<bool> onToggleShareSsh;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final textTheme = Theme.of(context).textTheme;
    final busy = busyLabel != null;
    final loginFlowActive =
        !loggedIn && (authState?.loginFlowActive ?? false);

    final IconData statusIcon;
    final Color statusColor;
    final String loginStatusLabel;
    if (loggedIn) {
      statusIcon = Icons.verified_user_rounded;
      statusColor = status.success;
      loginStatusLabel = 'Đã đăng nhập';
    } else if (loginFlowActive) {
      statusIcon = Icons.hourglass_top_rounded;
      statusColor = scheme.primary;
      loginStatusLabel = 'Đang đăng nhập';
    } else {
      statusIcon = Icons.lock_open_rounded;
      statusColor = status.warning;
      loginStatusLabel = 'Chưa đăng nhập';
    }

    return Material(
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: scheme.outlineVariant.withAlpha(110)),
      ),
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
                  child: Icon(statusIcon, color: statusColor, size: 20),
                ),
                const SizedBox(width: 10),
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
                            account.label,
                            style: textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w700,
                              color: scheme.onSurface,
                            ),
                          ),
                          if (loggedIn && account.plan.isNotEmpty)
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
                                account.plan.toUpperCase(),
                                style: textTheme.labelSmall?.copyWith(
                                  fontWeight: FontWeight.w700,
                                  color: scheme.onPrimaryContainer,
                                ),
                              ),
                            ),
                        ],
                      ),
                      if (loggedIn && account.email.isNotEmpty) ...[
                        const SizedBox(height: 3),
                        Text(
                          account.email,
                          style: textTheme.bodySmall?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurface,
                          ),
                        ),
                      ],
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          _StatusBadge(
                            label: loginStatusLabel,
                            background: statusColor.withAlpha(26),
                            foreground: statusColor,
                          ),
                          _StatusBadge(
                            label: account.hubRunning
                                ? 'Hub đang chạy'
                                : 'Hub chưa chạy',
                            background: account.hubRunning
                                ? status.success.withAlpha(24)
                                : scheme.surfaceContainerHighest,
                            foreground: account.hubRunning
                                ? status.success
                                : scheme.onSurfaceVariant,
                          ),
                          if (!account.enabled)
                            _StatusBadge(
                              label: 'Đã tắt',
                              background: scheme.errorContainer,
                              foreground: scheme.onErrorContainer,
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
            _AdaptiveAnimatedSection(
              reduceMotion: reduceMotion,
              duration: animDuration,
              child: !account.keyringReady
                  ? Padding(
                      key: ValueKey('keyring-missing-${account.id}'),
                      padding: const EdgeInsets.only(top: 10),
                      child: _SandboxKeyringWarningBanner(
                        key: Key('sandbox-keyring-warning-${account.id}'),
                      ),
                    )
                  : SizedBox.shrink(key: ValueKey('keyring-ok-${account.id}')),
            ),
            _AdaptiveAnimatedSection(
              reduceMotion: reduceMotion,
              duration: animDuration,
              child: busyLabel != null
                  ? Padding(
                      key: ValueKey('busy-${account.id}-$busyLabel'),
                      padding: const EdgeInsets.only(top: 10),
                      child: Row(
                        children: [
                          const ThrottledSpinner(size: 14, strokeWidth: 2),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              busyLabel!,
                              style: textTheme.bodySmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ],
                      ),
                    )
                  : SizedBox.shrink(key: ValueKey('idle-${account.id}')),
            ),
            _AdaptiveAnimatedSection(
              reduceMotion: reduceMotion,
              duration: animDuration,
              child: loggedIn
                  ? _SandboxQuotaBlock(
                      key: ValueKey(
                        'quota-${account.id}-${quota?.loading}-${quota?.hasData}',
                      ),
                      accountId: account.id,
                      report: quota,
                      onRefresh: onRefreshQuota,
                    )
                  : SizedBox.shrink(
                      key: ValueKey('quota-hidden-${account.id}'),
                    ),
            ),
            _AdaptiveAnimatedSection(
              reduceMotion: reduceMotion,
              duration: animDuration,
              child: loginFlowActive
                  ? Padding(
                      key: ValueKey(
                        'login-${account.id}-${authState!.phase}-${authState!.stage}',
                      ),
                      padding: const EdgeInsets.only(top: 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Divider(
                            height: 1,
                            thickness: 0.8,
                            color: scheme.outlineVariant.withAlpha(140),
                          ),
                          const SizedBox(height: 12),
                          AgyLoginPanel(
                            key: ValueKey('sandbox-login-panel-${account.id}'),
                            state: authState!,
                            busy: busy,
                            onSubmitCode: onSubmitCode,
                            onCancel: onCancelLogin,
                            onRestart: onStartLogin,
                            terminalHeight: 280,
                          ),
                        ],
                      ),
                    )
                  : SizedBox.shrink(
                      key: ValueKey('login-closed-${account.id}'),
                    ),
            ),
            _AdaptiveAnimatedSection(
              reduceMotion: reduceMotion,
              duration: animDuration,
              child: error != null
                  ? Padding(
                      key: ValueKey('err-${account.id}-$error'),
                      padding: const EdgeInsets.only(top: 10),
                      child: _SandboxErrorBanner(message: error!),
                    )
                  : SizedBox.shrink(key: ValueKey('no-err-${account.id}')),
            ),
            _SandboxSharingBlock(
              account: account,
              busy: busy,
              sharingBusy: sharingBusy,
              reduceMotion: reduceMotion,
              animDuration: animDuration,
              onToggleShareGit: onToggleShareGit,
              onToggleShareSsh: onToggleShareSsh,
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (!loggedIn && !loginFlowActive)
                  FilledButton.tonalIcon(
                    key: Key('sandbox-login-${account.id}'),
                    onPressed: busy ? null : onStartLogin,
                    icon: const Icon(Icons.login_rounded, size: 16),
                    label: const Text('Đăng nhập'),
                  ),
                if (loggedIn)
                  OutlinedButton.icon(
                    key: Key('sandbox-logout-${account.id}'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: scheme.error,
                    ),
                    onPressed: busy ? null : onLogout,
                    icon: const Icon(Icons.logout_rounded, size: 16),
                    label: const Text('Đăng xuất'),
                  ),
                OutlinedButton.icon(
                  key: Key('sandbox-rename-${account.id}'),
                  onPressed: busy ? null : onRename,
                  icon: const Icon(Icons.edit_rounded, size: 16),
                  label: const Text('Đổi tên'),
                ),
                TextButton.icon(
                  key: Key('sandbox-delete-${account.id}'),
                  style: TextButton.styleFrom(foregroundColor: scheme.error),
                  onPressed: busy ? null : onDelete,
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

class _SandboxQuotaBlock extends StatelessWidget {
  const _SandboxQuotaBlock({
    super.key,
    required this.accountId,
    required this.report,
    required this.onRefresh,
  });

  final String accountId;
  final QuotaReport? report;
  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final current = report;
    final groups = current == null
        ? const <ModelQuotaGroup>[]
        : current.groups
              .where((g) => g.buckets.isNotEmpty)
              .toList(growable: false);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 10, bottom: 8),
          child: Divider(
            height: 1,
            thickness: 0.8,
            color: scheme.outlineVariant.withAlpha(140),
          ),
        ),
        Row(
          children: [
            Icon(
              Icons.speed_rounded,
              size: 14,
              color: scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                'Quota',
                style: textTheme.labelMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
            if (current == null || current.loading) ...[
              const ThrottledSpinner(size: 12, strokeWidth: 1.6),
              const SizedBox(width: 6),
              Text(
                'Đang tải quota…',
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ] else
              Tooltip(
                message: 'Làm mới quota',
                child: InkWell(
                  key: Key('sandbox-refresh-quota-$accountId'),
                  borderRadius: BorderRadius.circular(8),
                  onTap: onRefresh,
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Icon(
                      Icons.refresh_rounded,
                      size: 15,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 6),
        if ((current == null || current.loading) && groups.isEmpty)
          Text(
            'Đang tải dữ liệu quota…',
            style: textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          )
        else if (groups.isEmpty)
          Text(
            current!.error.isEmpty
                ? 'Chưa có dữ liệu quota'
                : current.error,
            style: textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          )
        else
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < groups.length; i++) ...[
                if (i > 0) const SizedBox(height: 6),
                _SandboxQuotaGroup(group: groups[i]),
              ],
            ],
          ),
      ],
    );
  }
}

class _SandboxQuotaGroup extends StatelessWidget {
  const _SandboxQuotaGroup({required this.group});

  final ModelQuotaGroup group;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: scheme.surfaceContainer,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: scheme.outlineVariant.withAlpha(140)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            group.displayName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: textTheme.labelMedium?.copyWith(
              fontWeight: FontWeight.w700,
              color: scheme.primary,
            ),
          ),
          const SizedBox(height: 6),
          for (var i = 0; i < group.buckets.length; i++) ...[
            if (i > 0) const SizedBox(height: 6),
            _SandboxQuotaBucketRow(bucket: group.buckets[i]),
          ],
        ],
      ),
    );
  }
}

class _SandboxQuotaBucketRow extends StatelessWidget {
  const _SandboxQuotaBucketRow({required this.bucket});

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
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurface,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '${bucket.remainingPercent.round()}%',
              style: textTheme.labelSmall?.copyWith(
                fontFamily: 'monospace',
                fontWeight: FontWeight.w700,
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
          const SizedBox(height: 2),
          Text(
            resetText,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: textTheme.labelSmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
  }
}

class _StatusBadge extends StatelessWidget {
  const _StatusBadge({
    required this.label,
    required this.background,
    required this.foreground,
  });

  final String label;
  final Color background;
  final Color foreground;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          fontWeight: FontWeight.w600,
          color: foreground,
        ),
      ),
    );
  }
}

class _SandboxUnsupportedCard extends StatelessWidget {
  const _SandboxUnsupportedCard({super.key, required this.reason});

  final String reason;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final textTheme = Theme.of(context).textTheme;

    return Material(
      key: const Key('agy-sandbox-unsupported-card'),
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: status.warning.withAlpha(110)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Icon(
                Icons.info_outline_rounded,
                size: 20,
                color: status.warning,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Chưa dùng được tài khoản sandbox',
                    style: textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: scheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    reason,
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
    );
  }
}

class _SandboxEmptyCard extends StatelessWidget {
  const _SandboxEmptyCard({super.key});

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    return Material(
      key: const Key('agy-sandbox-empty'),
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: scheme.outlineVariant.withAlpha(100)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Chưa có tài khoản sandbox nào.',
              style: textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
                color: scheme.onSurface,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              'Thêm tài khoản để chạy nhiều tài khoản Antigravity độc lập trong sandbox bwrap, vẫn đọc-ghi chung thư mục project.',
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SandboxErrorCard extends StatelessWidget {
  const _SandboxErrorCard({
    super.key,
    required this.message,
    required this.onRetry,
  });

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    return Material(
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: scheme.error.withAlpha(110)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.error_outline_rounded, size: 18, color: scheme.error),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    message,
                    style: textTheme.bodySmall?.copyWith(
                      color: scheme.onSurface,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              key: const Key('sandbox-retry-button'),
              onPressed: onRetry,
              icon: const Icon(Icons.refresh_rounded, size: 16),
              label: const Text('Thử lại'),
            ),
          ],
        ),
      ),
    );
  }
}

class _SandboxKeyringWarningBanner extends StatelessWidget {
  const _SandboxKeyringWarningBanner({super.key});

  static const String message =
      'Thiếu gnome-keyring: hub, quota và context của tài khoản này có thể không dùng được';

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: status.warning.withAlpha(24),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: status.warning.withAlpha(110)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(
              Icons.warning_amber_rounded,
              size: 18,
              color: status.warning,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: scheme.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SandboxSharingBlock extends StatelessWidget {
  const _SandboxSharingBlock({
    required this.account,
    required this.busy,
    required this.sharingBusy,
    required this.reduceMotion,
    required this.animDuration,
    required this.onToggleShareGit,
    required this.onToggleShareSsh,
  });

  final AgySandboxAccount account;
  final bool busy;
  final _SandboxSharingOption? sharingBusy;
  final bool reduceMotion;
  final Duration animDuration;
  final ValueChanged<bool> onToggleShareGit;
  final ValueChanged<bool> onToggleShareSsh;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 10, bottom: 6),
          child: Divider(
            height: 1,
            thickness: 0.8,
            color: scheme.outlineVariant.withAlpha(140),
          ),
        ),
        _SandboxSharingTile(
          switchKey: Key('sandbox-share-git-${account.id}'),
          busyKey: Key('sandbox-share-git-busy-${account.id}'),
          title: 'Dùng thông tin Git của máy (chỉ đọc)',
          riskNote:
              'Gắn chỉ đọc ~/.git-credentials và ~/.config/git; agent trong sandbox có thể đọc thông tin xác thực Git.',
          value: account.shareGit,
          disabled: busy,
          tileBusy: sharingBusy == _SandboxSharingOption.git,
          reduceMotion: reduceMotion,
          animDuration: animDuration,
          onChanged: onToggleShareGit,
        ),
        const SizedBox(height: 6),
        _SandboxSharingTile(
          switchKey: Key('sandbox-share-ssh-${account.id}'),
          busyKey: Key('sandbox-share-ssh-busy-${account.id}'),
          title: 'Dùng khóa SSH của máy (chỉ đọc)',
          riskNote:
              'Gắn chỉ đọc ~/.ssh và SSH agent; agent trong sandbox có thể đọc khóa SSH hoặc dùng khóa đã nạp.',
          value: account.shareSsh,
          disabled: busy,
          tileBusy: sharingBusy == _SandboxSharingOption.ssh,
          reduceMotion: reduceMotion,
          animDuration: animDuration,
          onChanged: onToggleShareSsh,
        ),
      ],
    );
  }
}

class _SandboxSharingTile extends StatelessWidget {
  const _SandboxSharingTile({
    required this.switchKey,
    required this.busyKey,
    required this.title,
    required this.riskNote,
    required this.value,
    required this.disabled,
    required this.tileBusy,
    required this.reduceMotion,
    required this.animDuration,
    required this.onChanged,
  });

  final Key switchKey;
  final Key busyKey;
  final String title;
  final String riskNote;
  final bool value;
  final bool disabled;
  final bool tileBusy;
  final bool reduceMotion;
  final Duration animDuration;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                style: textTheme.bodySmall?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurface,
                ),
              ),
              const SizedBox(height: 1),
              Text(
                riskNote,
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        _AdaptiveAnimatedSection(
          reduceMotion: reduceMotion,
          duration: animDuration,
          child: tileBusy
              ? Padding(
                  key: ValueKey('spinner-$busyKey'),
                  padding: const EdgeInsets.only(right: 6),
                  child: ThrottledSpinner(
                    key: busyKey,
                    size: 16,
                    strokeWidth: 2,
                  ),
                )
              : SizedBox.shrink(key: ValueKey('idle-$busyKey')),
        ),
        Switch(
          key: switchKey,
          value: value,
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          onChanged: disabled ? null : onChanged,
        ),
      ],
    );
  }
}

class _SandboxErrorBanner extends StatelessWidget {
  const _SandboxErrorBanner({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: scheme.errorContainer,
        borderRadius: BorderRadius.circular(10),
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
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: scheme.onErrorContainer,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SandboxLabelDialog extends StatefulWidget {
  const _SandboxLabelDialog({
    required this.title,
    required this.confirmLabel,
    required this.hintText,
    this.initialValue = '',
  });

  final String title;
  final String confirmLabel;
  final String hintText;
  final String initialValue;

  @override
  State<_SandboxLabelDialog> createState() => _SandboxLabelDialogState();
}

class _SandboxLabelDialogState extends State<_SandboxLabelDialog> {
  late final TextEditingController _controller;
  String? _errorText;

  static const int _maxLabelChars = 60;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialValue);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final trimmed = _controller.text.trim();
    if (trimmed.isEmpty) {
      setState(() => _errorText = 'Tên tài khoản không được để trống');
      return;
    }
    if (trimmed.runes.length > _maxLabelChars) {
      setState(() => _errorText = 'Tên tài khoản quá dài (tối đa 60 ký tự)');
      return;
    }
    if (trimmed.runes.any((r) => r < 0x20 || r == 0x7f)) {
      setState(() => _errorText = 'Tên tài khoản chứa ký tự không hợp lệ');
      return;
    }
    Navigator.of(context).pop(trimmed);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        key: const Key('sandbox-label-field'),
        controller: _controller,
        autofocus: true,
        maxLength: _maxLabelChars,
        decoration: InputDecoration(
          labelText: 'Tên tài khoản',
          hintText: widget.hintText,
          errorText: _errorText,
          border: const OutlineInputBorder(),
        ),
        onChanged: (_) {
          if (_errorText != null) {
            setState(() => _errorText = null);
          }
        },
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Hủy'),
        ),
        FilledButton(
          key: const Key('sandbox-label-confirm'),
          onPressed: _submit,
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}
