import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/agy_auth/data/agy_sandbox_repository.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_sandbox_entities.dart';

/// Tên trường tài khoản agy gửi kèm sự kiện `chat:send` và `POST /api/chat/send` (hợp đồng T6).
const String kAgyAccountSendField = 'agyAccountId';

/// Lý do mặc định khi khóa chọn tài khoản sau khi conversation đã có lượt chạy.
const String kAgyAccountLockedReason =
    'Không đổi được tài khoản agy của cuộc hội thoại đã có lượt chạy: '
    'lịch sử gắn với dữ liệu của tài khoản hiện tại. '
    'Hãy tạo cuộc hội thoại mới để dùng tài khoản khác.';

/// Lý do khóa tạm thời khi conversation đang có lượt xử lý.
const String kAgyAccountTurnRunningReason =
    'Conversation đang có lượt chạy, hãy chờ xong hoặc dừng lượt rồi đổi tài khoản.';

/// Giá trị nội bộ đại diện cho tài khoản chính trong `PopupMenuButton` (tránh `null` bị coi là hủy menu).
const String _kMainMenuValue = '';

/// Trả `true` nếu [model] thuộc provider Antigravity (`agy:*`).
bool isAgyChatModel(String model) => model.startsWith('agy:');

/// Gắn hoặc gỡ trường `agyAccountId` trong payload `chat:send` / `POST /api/chat/send`.
///
/// Giá trị rỗng hoặc `null` đại diện cho Tài khoản chính nên không gửi trường này.
Map<String, dynamic> applyAgyAccountField(
  Map<String, dynamic> payload,
  String? accountId,
) {
  final trimmed = accountId?.trim() ?? '';
  if (trimmed.isEmpty) {
    payload.remove(kAgyAccountSendField);
  } else {
    payload[kAgyAccountSendField] = trimmed;
  }
  return payload;
}

/// Giao tiếp đọc/ghi tài khoản agy gắn với một conversation (hợp đồng T3).
abstract class ConversationAgyAccountStore {
  /// Lấy `accountId` đang gắn cho [conversationId] (`GET /api/conversation/agy-account?id=...`).
  /// Trả `null` khi conversation dùng Tài khoản chính.
  Future<AgySandboxResult<String?>> fetchAccount(
    String serverAddress,
    String conversationId,
  );

  /// Gắn hoặc gỡ tài khoản sandbox cho [conversationId] (`PUT /api/conversation/agy-account`).
  /// Truyền `accountId` là `null` hoặc chuỗi rỗng để quay về Tài khoản chính.
  Future<AgySandboxResult<String?>> setAccount(
    String serverAddress,
    String conversationId,
    String? accountId,
  );
}

/// Triển khai mặc định của [ConversationAgyAccountStore] gọi REST tới Rust server.
class RestConversationAgyAccountStore implements ConversationAgyAccountStore {
  const RestConversationAgyAccountStore();

  static const _timeout = Duration(seconds: 15);

  @override
  Future<AgySandboxResult<String?>> fetchAccount(
    String serverAddress,
    String conversationId,
  ) async {
    final encodedId = Uri.encodeQueryComponent(conversationId);
    try {
      final (status, body) = await restRequest(
        serverAddress,
        'GET',
        '/api/conversation/agy-account?id=$encodedId',
        timeout: _timeout,
      );
      if (status == 200) {
        return AgySandboxResult.success(_normalizeAccountId(body['accountId']));
      }
      return AgySandboxResult.failure(
        _extractError(status, body, 'Không đọc được tài khoản của hội thoại'),
      );
    } catch (e) {
      return AgySandboxResult.failure('Không kết nối được máy chủ: $e');
    }
  }

  @override
  Future<AgySandboxResult<String?>> setAccount(
    String serverAddress,
    String conversationId,
    String? accountId,
  ) async {
    final normalized = _normalizeAccountId(accountId);
    try {
      final (status, body) = await restRequest(
        serverAddress,
        'PUT',
        '/api/conversation/agy-account',
        body: {'conversationId': conversationId, 'accountId': normalized ?? ''},
        timeout: _timeout,
      );
      if (status == 200) {
        return AgySandboxResult.success(_normalizeAccountId(body['accountId']));
      }
      return AgySandboxResult.failure(
        _extractError(status, body, 'Không đổi được tài khoản agy'),
      );
    } catch (e) {
      return AgySandboxResult.failure('Không kết nối được máy chủ: $e');
    }
  }

  static String? _normalizeAccountId(dynamic raw) {
    if (raw is! String) return null;
    final trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static String _extractError(
    int status,
    Map<String, dynamic> body,
    String fallback,
  ) {
    final err = body['error'];
    if (err is String && err.trim().isNotEmpty) {
      return err.trim();
    }
    return '$fallback (HTTP $status)';
  }
}

/// Widget chọn **Tài khoản agy** cho cuộc hội thoại Antigravity.
///
/// - Trước lượt đầu (`hasTurns == false`): cho phép chọn **Tài khoản chính** hoặc một tài khoản
///   sandbox đã đăng nhập và đang bật. Tài khoản chưa đăng nhập hoặc bị tắt hiện mờ kèm lý do,
///   không chọn được.
/// - Nếu đã có `conversationId`: thay đổi gửi `PUT /api/conversation/agy-account`, chỉ đổi trạng
///   thái sau khi máy chủ xác nhận và luôn đối soát lại bằng `GET`.
/// - Nếu chưa có `conversationId` (hội thoại mới chưa gửi lượt đầu): gọi [onChanged] để nơi gửi
///   truyền `agyAccountId` trong `chat:send`.
/// - Sau lượt đầu (`hasTurns == true`): khóa lại, chỉ hiển thị nhãn tài khoản kèm banner lý do.
class AgyAccountPicker extends StatefulWidget {
  const AgyAccountPicker({
    super.key,
    required this.serverAddress,
    this.conversationId,
    this.selectedAccountId,
    this.onChanged,
    this.hasTurns = false,
    this.turnRunning = false,
    this.repository,
    this.accountStore,
    this.mainAccountLabel = 'Tài khoản chính',
    this.mainAccountEmail = '',
    this.showLockedReasonBanner = true,
  });

  final String serverAddress;

  /// `null` hoặc rỗng khi bắt đầu cuộc hội thoại mới chưa tạo trên máy chủ.
  final String? conversationId;

  /// `null` hoặc rỗng nghĩa là Tài khoản chính.
  final String? selectedAccountId;

  /// Gọi khi tài khoản thay đổi (đã được server xác nhận nếu có [conversationId]).
  final ValueChanged<String?>? onChanged;

  /// `true` khi cuộc hội thoại đã có ít nhất một lượt — khóa đổi tài khoản.
  final bool hasTurns;

  /// `true` khi có lượt chat đang chạy — tạm khóa đổi tài khoản.
  final bool turnRunning;

  /// Mặc định dùng [AgySandboxRepositoryImpl] gắn với socket toàn cục.
  final AgySandboxRepository? repository;

  /// Mặc định dùng [RestConversationAgyAccountStore].
  final ConversationAgyAccountStore? accountStore;

  final String mainAccountLabel;
  final String mainAccountEmail;

  /// Hiện banner giải thích ngay bên dưới chip khi tài khoản bị khóa.
  final bool showLockedReasonBanner;

  @override
  State<AgyAccountPicker> createState() => _AgyAccountPickerState();
}

class _AgyAccountPickerState extends State<AgyAccountPicker> {
  AgySandboxRepository? _defaultRepo;

  AgySandboxRepository get _repo =>
      widget.repository ??
      (_defaultRepo ??= AgySandboxRepositoryImpl(AppDependencies.socket));

  ConversationAgyAccountStore get _store =>
      widget.accountStore ?? const RestConversationAgyAccountStore();

  AgySandboxAvailability? _availability;
  List<AgySandboxAccount> _accounts = const [];
  String? _selectedAccountId;

  bool _loading = true;
  bool _saving = false;
  String? _loadError;
  String? _actionError;
  int _loadSeq = 0;

  StreamSubscription<AgySandboxAuthUpdate>? _authSub;
  StreamSubscription<void>? _reconnectSub;

  String? get _conversationId {
    final trimmed = widget.conversationId?.trim() ?? '';
    return trimmed.isEmpty ? null : trimmed;
  }

  static String? _normalize(String? value) {
    final trimmed = value?.trim() ?? '';
    return trimmed.isEmpty ? null : trimmed;
  }

  @override
  void initState() {
    super.initState();
    _selectedAccountId = _normalize(widget.selectedAccountId);
    _subscribe();
    unawaited(_reload());
  }

  @override
  void didUpdateWidget(covariant AgyAccountPicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    final repoChanged = oldWidget.repository != widget.repository;
    final serverChanged = oldWidget.serverAddress != widget.serverAddress;
    final convoChanged =
        _normalize(oldWidget.conversationId) !=
        _normalize(widget.conversationId);
    final selectedChanged =
        _normalize(oldWidget.selectedAccountId) !=
        _normalize(widget.selectedAccountId);

    if (selectedChanged && !_saving) {
      _selectedAccountId = _normalize(widget.selectedAccountId);
    }

    if (repoChanged) {
      _subscribe();
      unawaited(_reload());
    } else if (serverChanged || convoChanged) {
      _actionError = null;
      unawaited(_reload());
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
    _authSub = _repo.authUpdates.listen((_) {
      if (mounted && !_saving) {
        unawaited(_reload(silent: true));
      }
    });
    _reconnectSub = _repo.reconnectEvents.listen((_) {
      if (mounted && !_saving) {
        unawaited(_reload(silent: true));
      }
    });
  }

  Future<void> _reload({bool silent = false}) async {
    final seq = ++_loadSeq;
    final server = widget.serverAddress;
    final convoId = _conversationId;

    if (!silent) {
      setState(() {
        _loading = true;
        _loadError = null;
      });
    }

    // Đối soát tài khoản đã gắn nếu hội thoại đã tồn tại trên máy chủ.
    final convoFuture = convoId != null
        ? _store.fetchAccount(server, convoId)
        : Future<AgySandboxResult<String?>?>.value(null);
    final availFuture = _repo.fetchAvailability(server);

    final availRes = await availFuture;
    final convoRes = await convoFuture;
    if (!mounted || seq != _loadSeq) return;

    if (convoRes != null && convoRes.ok) {
      _selectedAccountId = convoRes.data;
    }

    if (!availRes.ok || availRes.data == null) {
      setState(() {
        _loading = false;
        _loadError = availRes.error.isNotEmpty
            ? availRes.error
            : 'Không kiểm tra được tài khoản sandbox';
      });
      return;
    }

    final availability = availRes.data!;
    if (!availability.supported) {
      setState(() {
        _loading = false;
        _availability = availability;
        _accounts = const [];
        _loadError = null;
      });
      return;
    }

    final listRes = await _repo.listAccounts(server);
    if (!mounted || seq != _loadSeq) return;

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

    setState(() {
      _loading = false;
      _availability = availability;
      _accounts = listRes.data!;
      _loadError = null;
    });
  }

  Future<void> _selectMenuValue(String menuValue) async {
    if (_saving || widget.hasTurns || widget.turnRunning) return;
    final nextAccountId = _normalize(menuValue);
    if (nextAccountId == _selectedAccountId) return;

    // Kiểm tra lại trạng thái tài khoản sandbox trước khi gửi.
    if (nextAccountId != null) {
      final target = _accounts.where((a) => a.id == nextAccountId).firstOrNull;
      if (target == null || !target.enabled || !target.loggedIn) {
        return;
      }
    }

    final convoId = _conversationId;
    if (convoId == null) {
      // Hội thoại mới chưa có id: lưu lựa chọn cục bộ, nơi gửi sẽ truyền `agyAccountId` qua `chat:send`.
      setState(() {
        _selectedAccountId = nextAccountId;
        _actionError = null;
      });
      widget.onChanged?.call(nextAccountId);
      return;
    }

    final server = widget.serverAddress;
    final previousAccountId = _selectedAccountId;
    setState(() {
      _saving = true;
      _actionError = null;
    });

    AgySandboxResult<String?> putRes;
    try {
      putRes = await _store.setAccount(server, convoId, nextAccountId);
    } catch (e) {
      putRes = AgySandboxResult.failure('Không đổi được tài khoản agy: $e');
    }
    if (!mounted) return;

    // Đối soát trạng thái thật từ máy chủ sau mọi thao tác ghi (quy tắc 00.4 & 00.5).
    AgySandboxResult<String?>? reconciled;
    try {
      reconciled = await _store.fetchAccount(server, convoId);
    } catch (_) {
      reconciled = null;
    }
    if (!mounted) return;

    final String? confirmed;
    if (reconciled != null && reconciled.ok) {
      confirmed = reconciled.data;
    } else if (putRes.ok) {
      confirmed = putRes.data;
    } else {
      confirmed = previousAccountId;
    }

    setState(() {
      _saving = false;
      _selectedAccountId = confirmed;
      _actionError = putRes.ok
          ? null
          : (putRes.error.isNotEmpty
                ? putRes.error
                : 'Không đổi được tài khoản agy');
    });

    if (confirmed != previousAccountId) {
      widget.onChanged?.call(confirmed);
    }
  }

  AgySandboxAccount? get _selectedSandbox {
    final id = _selectedAccountId;
    if (id == null) return null;
    return _accounts.where((a) => a.id == id).firstOrNull;
  }

  String _currentAccountLabel() {
    final id = _selectedAccountId;
    if (id == null) return widget.mainAccountLabel;
    final match = _selectedSandbox;
    if (match != null && match.label.trim().isNotEmpty) {
      return match.label.trim();
    }
    return id;
  }

  bool get _isSelectedMissing =>
      _selectedAccountId != null &&
      !_loading &&
      _loadError == null &&
      _availability?.supported == true &&
      _selectedSandbox == null;

  @override
  Widget build(BuildContext context) {
    final reduceMotion = reduceMotionOf(context);
    final animDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 200);

    final mainContent = _buildMainContent(context);
    final secondaryBanner = _buildSecondaryBanner(context);

    return Column(
      key: const Key('agy-account-picker'),
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        IgnorePointer(
          ignoring: _saving,
          child: _AdaptiveAnimatedSwitch(
            reduceMotion: reduceMotion,
            duration: animDuration,
            child: mainContent,
          ),
        ),
        _AdaptiveAnimatedSwitch(
          reduceMotion: reduceMotion,
          duration: animDuration,
          child: secondaryBanner,
        ),
      ],
    );
  }

  Widget _buildMainContent(BuildContext context) {
    final currentLabel = _currentAccountLabel();
    final isSandbox = _selectedAccountId != null;

    // Đã có lượt: luôn khóa hiển thị nhãn kèm giải thích, kể cả khi đang tải/lỗi danh sách.
    if (widget.hasTurns) {
      return _LockedAccountChip(
        key: ValueKey('locked-${_selectedAccountId ?? 'main'}'),
        label: currentLabel,
        isSandbox: isSandbox,
        tooltip: kAgyAccountLockedReason,
      );
    }

    if (_loading) {
      return _StatusChip(
        key: const ValueKey('loading'),
        widgetKey: const Key('agy-account-loading'),
        leading: const ThrottledSpinner(size: 13, strokeWidth: 1.8),
        label: 'Đang tải tài khoản agy…',
      );
    }

    if (_loadError != null) {
      return _ErrorChip(
        key: ValueKey('load-error-$_loadError'),
        message: _loadError!,
        onRetry: _reload,
      );
    }

    if (_saving) {
      return _StatusChip(
        key: const ValueKey('saving'),
        widgetKey: const Key('agy-account-saving'),
        leading: const ThrottledSpinner(size: 13, strokeWidth: 1.8),
        label: 'Đang đổi tài khoản…',
      );
    }

    final availability = _availability;
    if (availability != null && !availability.supported) {
      final tooltip = availability.reason.trim().isNotEmpty
          ? availability.reason.trim()
          : 'Máy chủ chưa hỗ trợ tài khoản sandbox bwrap';
      return _StaticAccountChip(
        key: const ValueKey('unsupported'),
        widgetKey: const Key('agy-account-unavailable-note'),
        label: currentLabel,
        isSandbox: isSandbox,
        tooltip: tooltip,
        helperText: availability.isNonLinuxServer
            ? null
            : 'Chỉ dùng Tài khoản chính',
      );
    }

    if (widget.turnRunning) {
      return _LockedAccountChip(
        key: ValueKey('turn-running-${_selectedAccountId ?? 'main'}'),
        label: currentLabel,
        isSandbox: isSandbox,
        tooltip: kAgyAccountTurnRunningReason,
      );
    }

    return _EditableAccountSelector(
      key: ValueKey(
        'selector-${_selectedAccountId ?? 'main'}-${_accounts.length}',
      ),
      selectedAccountId: _selectedAccountId,
      currentLabel: currentLabel,
      mainAccountLabel: widget.mainAccountLabel,
      mainAccountEmail: widget.mainAccountEmail,
      accounts: _accounts,
      isSelectedMissing: _isSelectedMissing,
      onSelected: _selectMenuValue,
    );
  }

  Widget _buildSecondaryBanner(BuildContext context) {
    if (_actionError != null) {
      return Padding(
        key: ValueKey('action-error-$_actionError'),
        padding: const EdgeInsets.only(top: 6),
        child: _InlineBanner(
          bannerKey: const Key('agy-account-action-error'),
          icon: Icons.error_outline_rounded,
          message: _actionError!,
          isError: true,
          onDismiss: () => setState(() => _actionError = null),
        ),
      );
    }

    if (widget.hasTurns && widget.showLockedReasonBanner) {
      return const Padding(
        key: ValueKey('locked-reason-banner'),
        padding: EdgeInsets.only(top: 6),
        child: _InlineBanner(
          bannerKey: Key('agy-account-locked-banner'),
          icon: Icons.lock_outline_rounded,
          message: kAgyAccountLockedReason,
        ),
      );
    }

    if (!widget.hasTurns && widget.turnRunning) {
      return const Padding(
        key: ValueKey('turn-running-banner'),
        padding: EdgeInsets.only(top: 6),
        child: _InlineBanner(
          bannerKey: Key('agy-account-turn-running-banner'),
          icon: Icons.hourglass_top_rounded,
          message: kAgyAccountTurnRunningReason,
        ),
      );
    }

    if (_isSelectedMissing) {
      return Padding(
        key: ValueKey('missing-account-$_selectedAccountId'),
        padding: const EdgeInsets.only(top: 6),
        child: _InlineBanner(
          bannerKey: const Key('agy-account-missing-banner'),
          icon: Icons.warning_amber_rounded,
          message: 'Tài khoản sandbox đã chọn không còn tồn tại. Hãy chọn tài khoản khác trước khi gửi.',
          isWarning: true,
        ),
      );
    }

    return const SizedBox.shrink(key: ValueKey('no-banner'));
  }
}

class _AdaptiveAnimatedSwitch extends StatelessWidget {
  const _AdaptiveAnimatedSwitch({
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
      alignment: Alignment.topLeft,
      child: AnimatedSwitcher(
        duration: duration,
        switchInCurve: Curves.easeOutCubic,
        switchOutCurve: Curves.easeInCubic,
        child: child,
      ),
    );
  }
}

class _EditableAccountSelector extends StatelessWidget {
  const _EditableAccountSelector({
    super.key,
    required this.selectedAccountId,
    required this.currentLabel,
    required this.mainAccountLabel,
    required this.mainAccountEmail,
    required this.accounts,
    required this.isSelectedMissing,
    required this.onSelected,
  });

  final String? selectedAccountId;
  final String currentLabel;
  final String mainAccountLabel;
  final String mainAccountEmail;
  final List<AgySandboxAccount> accounts;
  final bool isSelectedMissing;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final textTheme = Theme.of(context).textTheme;
    final isSandbox = selectedAccountId != null;

    final accentColor = isSelectedMissing
        ? status.warning
        : isSandbox
        ? scheme.primary
        : scheme.onSurface;
    final borderColor = isSelectedMissing
        ? status.warning.withValues(alpha: 0.55)
        : isSandbox
        ? scheme.primary.withValues(alpha: 0.45)
        : scheme.outlineVariant;
    final fillColor = isSandbox
        ? scheme.primaryContainer.withValues(alpha: 0.35)
        : scheme.surfaceContainerHighest.withValues(alpha: 0.72);

    return PopupMenuButton<String>(
      key: const Key('agy-account-selector'),
      tooltip: 'Chọn tài khoản agy cho cuộc hội thoại mới',
      onSelected: onSelected,
      color: scheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: scheme.outlineVariant, width: 0.8),
      ),
      itemBuilder: (menuContext) => [
        _buildHeaderItem(menuContext),
        const PopupMenuDivider(height: 1),
        _buildAccountItem(
          menuContext,
          itemKey: const Key('agy-account-option-main'),
          value: _kMainMenuValue,
          title: mainAccountLabel,
          subtitle: mainAccountEmail.trim().isNotEmpty
              ? mainAccountEmail.trim()
              : 'Chạy ngoài sandbox trên tài khoản mặc định',
          icon: Icons.account_circle_outlined,
          selected: selectedAccountId == null,
          enabled: true,
        ),
        if (accounts.isEmpty)
          PopupMenuItem<String>(
            enabled: false,
            height: 44,
            child: Text(
              'Chưa có tài khoản sandbox nào (thêm ở màn Tài khoản)',
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          )
        else ...[
          const PopupMenuDivider(height: 1),
          for (final account in accounts)
            _buildSandboxItem(menuContext, account),
        ],
      ],
      child: Material(
        color: fillColor,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: borderColor, width: 0.85),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                isSandbox
                    ? Icons.shield_outlined
                    : Icons.account_circle_outlined,
                size: 16,
                color: accentColor,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  'Tài khoản agy: $currentLabel',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.labelMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurface,
                  ),
                ),
              ),
              const SizedBox(width: 4),
              Icon(
                Icons.arrow_drop_down_rounded,
                size: 18,
                color: scheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }

  PopupMenuEntry<String> _buildHeaderItem(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    return PopupMenuItem<String>(
      enabled: false,
      height: 36,
      child: Text(
        'Tài khoản agy',
        style: textTheme.labelMedium?.copyWith(
          fontWeight: FontWeight.w700,
          color: scheme.primary,
        ),
      ),
    );
  }

  PopupMenuItem<String> _buildSandboxItem(
    BuildContext context,
    AgySandboxAccount account,
  ) {
    final isSelectable = account.enabled && account.loggedIn;
    final String? disabledReason;
    if (!account.enabled) {
      disabledReason = 'Đang bị tắt — không thể chọn';
    } else if (!account.loggedIn) {
      disabledReason = 'Chưa đăng nhập — đăng nhập ở màn Tài khoản';
    } else {
      disabledReason = null;
    }

    final subtitle =
        disabledReason ??
        (account.email.trim().isNotEmpty
            ? account.email.trim()
            : 'Sandbox đã sẵn sàng');

    return _buildAccountItem(
      context,
      itemKey: Key('agy-account-option-${account.id}'),
      reasonKey: disabledReason != null
          ? Key('agy-account-option-disabled-reason-${account.id}')
          : null,
      value: account.id,
      title: account.label.trim().isNotEmpty
          ? account.label.trim()
          : account.id,
      subtitle: subtitle,
      badge: isSelectable && account.plan.trim().isNotEmpty
          ? account.plan.trim().toUpperCase()
          : null,
      hubRunning: isSelectable && account.hubRunning,
      icon: isSelectable ? Icons.shield_outlined : Icons.lock_open_rounded,
      selected: selectedAccountId == account.id,
      enabled: isSelectable,
    );
  }

  PopupMenuItem<String> _buildAccountItem(
    BuildContext context, {
    required Key itemKey,
    Key? reasonKey,
    required String value,
    required String title,
    required String subtitle,
    String? badge,
    bool hubRunning = false,
    required IconData icon,
    required bool selected,
    required bool enabled,
  }) {
    final scheme = context.scheme;
    final status = context.status;
    final textTheme = Theme.of(context).textTheme;

    final content = Row(
      children: [
        Icon(
          icon,
          size: 18,
          color: enabled
              ? (selected ? scheme.primary : scheme.onSurfaceVariant)
              : scheme.onSurfaceVariant,
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Flexible(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.bodyMedium?.copyWith(
                        fontWeight: selected
                            ? FontWeight.w700
                            : FontWeight.w600,
                        color: enabled
                            ? scheme.onSurface
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  if (badge != null) ...[
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.primaryContainer,
                        borderRadius: BorderRadius.circular(5),
                      ),
                      child: Text(
                        badge,
                        style: textTheme.labelSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: scheme.onPrimaryContainer,
                        ),
                      ),
                    ),
                  ],
                  if (hubRunning) ...[
                    const SizedBox(width: 6),
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: status.success,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                key: reasonKey,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: textTheme.labelSmall?.copyWith(
                  color: enabled ? scheme.onSurfaceVariant : status.warning,
                ),
              ),
            ],
          ),
        ),
        if (selected) ...[
          const SizedBox(width: 8),
          Icon(Icons.check_rounded, size: 18, color: scheme.primary),
        ],
      ],
    );

    return PopupMenuItem<String>(
      key: itemKey,
      value: value,
      enabled: enabled,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: enabled ? content : Opacity(opacity: 0.55, child: content),
    );
  }
}

class _LockedAccountChip extends StatelessWidget {
  const _LockedAccountChip({
    super.key,
    required this.label,
    required this.isSandbox,
    required this.tooltip,
  });

  final String label;
  final bool isSandbox;
  final String tooltip;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    return Tooltip(
      message: tooltip,
      child: Container(
        key: const Key('agy-account-locked'),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: scheme.outlineVariant.withValues(alpha: 0.9),
            width: 0.85,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.lock_outline_rounded,
              size: 15,
              color: scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 6),
            Icon(
              isSandbox ? Icons.shield_outlined : Icons.account_circle_outlined,
              size: 15,
              color: isSandbox ? scheme.primary : scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                'Tài khoản agy: $label',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textTheme.labelMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StaticAccountChip extends StatelessWidget {
  const _StaticAccountChip({
    super.key,
    required this.widgetKey,
    required this.label,
    required this.isSandbox,
    required this.tooltip,
    this.helperText,
  });

  final Key widgetKey;
  final String label;
  final bool isSandbox;
  final String tooltip;
  final String? helperText;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    return Tooltip(
      message: tooltip,
      child: Container(
        key: widgetKey,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: scheme.outlineVariant.withValues(alpha: 0.85),
            width: 0.85,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              isSandbox ? Icons.shield_outlined : Icons.account_circle_outlined,
              size: 15,
              color: scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                helperText != null
                    ? 'Tài khoản agy: $label ($helperText)'
                    : 'Tài khoản agy: $label',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textTheme.labelMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({
    super.key,
    required this.widgetKey,
    required this.leading,
    required this.label,
  });

  final Key widgetKey;
  final Widget leading;
  final String label;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    return Container(
      key: widgetKey,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: scheme.outlineVariant, width: 0.85),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          leading,
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: textTheme.labelMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ErrorChip extends StatelessWidget {
  const _ErrorChip({super.key, required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    return Container(
      key: const Key('agy-account-error'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: scheme.errorContainer.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: scheme.error.withValues(alpha: 0.45),
          width: 0.85,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.error_outline_rounded,
            size: 15,
            color: scheme.onErrorContainer,
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              message,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: textTheme.labelSmall?.copyWith(
                color: scheme.onErrorContainer,
              ),
            ),
          ),
          const SizedBox(width: 6),
          TextButton(
            key: const Key('agy-account-retry'),
            onPressed: onRetry,
            style: TextButton.styleFrom(
              foregroundColor: scheme.onErrorContainer,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              minimumSize: const Size(0, 28),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: const Text('Thử lại'),
          ),
        ],
      ),
    );
  }
}

class _InlineBanner extends StatelessWidget {
  const _InlineBanner({
    required this.bannerKey,
    required this.icon,
    required this.message,
    this.isError = false,
    this.isWarning = false,
    this.onDismiss,
  });

  final Key bannerKey;
  final IconData icon;
  final String message;
  final bool isError;
  final bool isWarning;
  final VoidCallback? onDismiss;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final textTheme = Theme.of(context).textTheme;

    final Color bgColor;
    final Color fgColor;
    final Color borderColor;
    if (isError) {
      bgColor = scheme.errorContainer;
      fgColor = scheme.onErrorContainer;
      borderColor = scheme.error.withValues(alpha: 0.4);
    } else if (isWarning) {
      bgColor = status.warning.withValues(alpha: 0.14);
      fgColor = status.warning;
      borderColor = status.warning.withValues(alpha: 0.4);
    } else {
      bgColor = scheme.surfaceContainerHighest.withValues(alpha: 0.55);
      fgColor = scheme.onSurfaceVariant;
      borderColor = scheme.outlineVariant.withValues(alpha: 0.8);
    }

    return Container(
      key: bannerKey,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: borderColor, width: 0.8),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 15, color: fgColor),
          ),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              message,
              style: textTheme.labelSmall?.copyWith(color: fgColor),
            ),
          ),
          if (onDismiss != null) ...[
            const SizedBox(width: 4),
            InkWell(
              onTap: onDismiss,
              borderRadius: BorderRadius.circular(6),
              child: Padding(
                padding: const EdgeInsets.all(2),
                child: Icon(Icons.close_rounded, size: 14, color: fgColor),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
