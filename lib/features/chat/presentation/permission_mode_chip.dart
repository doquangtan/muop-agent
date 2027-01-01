import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/settings/domain/permission_mode_repository.dart';

/// Provider có quyền dùng tool để chỉnh trong khung chat: `claude`, `agy`, `codex` hoặc `opencode`.
String? permissionProviderOf(String model) {
  if (model.startsWith('claude-cli:')) return 'claude';
  if (model.startsWith('agy:')) return 'agy';
  if (model.startsWith('codex:')) return 'codex';
  if (model.startsWith('opencode:')) return 'opencode';
  return null;
}

/// Kết quả đọc chế độ quyền kèm thông báo lỗi tiếng Việt từ máy chủ (khi `ok: false`).
class PermissionModeFetchResult {
  const PermissionModeFetchResult({this.state, this.error, this.accountId});

  final PermissionModeState? state;
  final String? error;

  /// Tài khoản agy thực tế mà máy chủ trả về (`main` hoặc `sb-...`).
  final String? accountId;
}

/// Repository biết truyền `accountId` / `conversationId` cho `agy` và trả về lỗi thật từ server.
abstract interface class AccountAwarePermissionModeRepository
    implements PermissionModeRepository {
  Future<PermissionModeFetchResult> fetchForAccount({
    required String address,
    required String provider,
    String? accountId,
    String? conversationId,
  });

  Future<String?> saveForAccount({
    required String address,
    required String provider,
    required bool fullAccess,
    String? accountId,
    String? conversationId,
  });
}

/// Truyền tài khoản agy đang chọn (hoặc conversation đã có) xuống [PermissionModeChip]
/// bên trong `ChatCanvasView` mà không cần sửa chữ ký gọi ở composer.
class PermissionModeAccountScope extends InheritedWidget {
  const PermissionModeAccountScope({
    super.key,
    this.accountId,
    this.conversationId,
    required super.child,
  });

  final String? accountId;
  final String? conversationId;

  static PermissionModeAccountScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<PermissionModeAccountScope>();

  @override
  bool updateShouldNotify(PermissionModeAccountScope oldWidget) =>
      oldWidget.accountId != accountId ||
      oldWidget.conversationId != conversationId;
}

String? _normalizeScopeId(String? value) {
  final trimmed = value?.trim() ?? '';
  return trimmed.isEmpty ? null : trimmed;
}

bool _isSandboxAccountId(String? value) {
  final id = _normalizeScopeId(value);
  return id != null && id != 'main';
}

/// Dựng URI `GET /api/settings/permission` có kèm `accountId`/`conversationId` cho `agy`.
Uri buildPermissionModeQueryUri(
  String baseUrl, {
  required String provider,
  String? accountId,
  String? conversationId,
}) {
  final params = <String, String>{'provider': provider};
  if (provider == 'agy') {
    final conv = _normalizeScopeId(conversationId);
    final acc = _normalizeScopeId(accountId);
    if (conv != null) params['conversationId'] = conv;
    if (acc != null && acc != 'main') params['accountId'] = acc;
  }
  return Uri.parse('$baseUrl/api/settings/permission')
      .replace(queryParameters: params);
}

/// Dựng thân JSON `POST /api/settings/permission` có kèm `accountId`/`conversationId` cho `agy`.
Map<String, dynamic> buildPermissionModePostBody({
  required String provider,
  required bool fullAccess,
  String? accountId,
  String? conversationId,
}) {
  final body = <String, dynamic>{
    'provider': provider,
    'mode': fullAccess ? 'full' : 'ask',
  };
  if (provider == 'agy') {
    final conv = _normalizeScopeId(conversationId);
    final acc = _normalizeScopeId(accountId);
    if (conv != null) body['conversationId'] = conv;
    if (acc != null && acc != 'main') body['accountId'] = acc;
  }
  return body;
}

/// Phân tích phản hồi `GET /api/settings/permission`, giữ nguyên thông báo lỗi tiếng Việt khi `ok: false`.
PermissionModeFetchResult parsePermissionModeGetResponse(
  int status,
  String text,
) {
  if (status != 200) {
    return PermissionModeFetchResult(
      error: 'Không đọc được quyền (HTTP $status)',
    );
  }
  try {
    final body = text.isEmpty ? null : jsonDecode(text);
    if (body is! Map) {
      return const PermissionModeFetchResult(
        error: 'Phản hồi quyền không hợp lệ',
      );
    }
    if (body['ok'] != true) {
      final err = '${body['error'] ?? ''}'.trim();
      return PermissionModeFetchResult(
        error: err.isNotEmpty ? err : 'Không đọc được quyền',
      );
    }
    final rawAccount = '${body['accountId'] ?? ''}'.trim();
    return PermissionModeFetchResult(
      state: PermissionModeState(
        fullAccess: body['mode'] == 'full',
        editable: body['editable'] == true,
      ),
      accountId: rawAccount.isEmpty ? null : rawAccount,
    );
  } catch (_) {
    return const PermissionModeFetchResult(
      error: 'Không đọc được dữ liệu quyền từ máy chủ',
    );
  }
}

/// Phân tích phản hồi `POST /api/settings/permission`. Trả `null` khi thành công, hoặc thông báo lỗi.
String? parsePermissionModePostResponse(int status, String text) {
  try {
    final body = text.isEmpty ? null : jsonDecode(text);
    if (status == 200 && body is Map && body['ok'] == true) {
      return null;
    }
    final error = body is Map ? '${body['error'] ?? ''}'.trim() : '';
    return error.isNotEmpty ? error : 'Không lưu được chế độ quyền';
  } catch (_) {
    return 'Không lưu được chế độ quyền';
  }
}

Future<PermissionModeFetchResult> _fetchAgyPermissionMode({
  required String address,
  String? accountId,
  String? conversationId,
}) async {
  final baseUrl = normalizeBaseUrl(address);
  if (baseUrl.isEmpty) {
    return const PermissionModeFetchResult(
      error: 'Chưa kết nối máy chủ để đọc quyền',
    );
  }
  try {
    final reply = await httpRequest(
      'GET',
      buildPermissionModeQueryUri(
        baseUrl,
        provider: 'agy',
        accountId: accountId,
        conversationId: conversationId,
      ),
      timeout: const Duration(seconds: 12),
    );
    return parsePermissionModeGetResponse(reply.status, reply.text);
  } catch (_) {
    return const PermissionModeFetchResult(
      error: 'Không kết nối được máy chủ để đọc quyền',
    );
  }
}

Future<String?> _saveAgyPermissionMode({
  required String address,
  required bool fullAccess,
  String? accountId,
  String? conversationId,
}) async {
  final baseUrl = normalizeBaseUrl(address);
  if (baseUrl.isEmpty) {
    return 'Chưa kết nối máy chủ để lưu quyền';
  }
  try {
    final reply = await httpRequest(
      'POST',
      Uri.parse('$baseUrl/api/settings/permission'),
      json: buildPermissionModePostBody(
        provider: 'agy',
        fullAccess: fullAccess,
        accountId: accountId,
        conversationId: conversationId,
      ),
      timeout: const Duration(seconds: 8),
    );
    return parsePermissionModePostResponse(reply.status, reply.text);
  } catch (_) {
    return 'Không kết nối được máy chủ. Thử lại sau.';
  }
}

/// Công tắc quyền dùng tool, đặt trong khung chat cho Claude, agy và Codex (một widget, mọi nền tảng).
///
/// Hỏi: mỗi tool cần quyền hiện thẻ Cho phép / Từ chối. Toàn quyền: không hỏi từng lệnh.
/// Với agy, quyền là preset của hub đúng tài khoản đang chọn (hoặc tài khoản gắn với conversation).
/// Trạng thái chỉ đổi khi máy chủ xác nhận; sau khi lưu hoặc lỗi đều đối soát lại từ máy chủ.
class PermissionModeChip extends StatefulWidget {
  const PermissionModeChip({
    super.key,
    required this.serverAddress,
    required this.provider,
    required this.repository,
    this.accountId,
    this.conversationId,
    this.connectEvents,
  });

  final String serverAddress;

  /// `claude`, `agy`, `codex` hoặc `opencode`
  final String provider;
  final PermissionModeRepository repository;

  /// Tài khoản agy sandbox cho chat mới (null/`main` = Main). Không truyền thì lấy từ [PermissionModeAccountScope].
  final String? accountId;

  /// Conversation đã có (server ưu tiên tài khoản đã gắn với conversation). Không truyền thì lấy từ [PermissionModeAccountScope].
  final String? conversationId;
  final Stream<void>? connectEvents;

  @override
  State<PermissionModeChip> createState() => _PermissionModeChipState();
}

class _PermissionModeChipState extends State<PermissionModeChip> {
  bool _loading = true;
  bool _failed = false;
  bool _saving = false;
  int _loadSeq = 0;
  PermissionModeState? _state;
  String? _errorMessage;
  String? _resolvedAccountId;
  String? _scopedAccountId;
  String? _scopedConversationId;
  bool _initialized = false;
  StreamSubscription<void>? _reconnectSub;

  String? get _effectiveAccountId => widget.provider == 'agy'
      ? _normalizeScopeId(widget.accountId ?? _scopedAccountId)
      : null;

  String? get _effectiveConversationId => widget.provider == 'agy'
      ? _normalizeScopeId(widget.conversationId ?? _scopedConversationId)
      : null;

  @override
  void initState() {
    super.initState();
    _subscribeReconnect();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scope = PermissionModeAccountScope.maybeOf(context);
    final nextAccount = _normalizeScopeId(scope?.accountId);
    final nextConv = _normalizeScopeId(scope?.conversationId);
    final scopeChanged =
        _scopedAccountId != nextAccount || _scopedConversationId != nextConv;
    _scopedAccountId = nextAccount;
    _scopedConversationId = nextConv;
    if (!_initialized) {
      _initialized = true;
      unawaited(_load(allowSetState: false));
    } else if (scopeChanged && widget.provider == 'agy') {
      unawaited(_load(allowSetState: false));
    }
  }

  @override
  void didUpdateWidget(covariant PermissionModeChip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.connectEvents != widget.connectEvents) {
      _reconnectSub?.cancel();
      _subscribeReconnect();
    }
    if (oldWidget.provider != widget.provider ||
        oldWidget.serverAddress != widget.serverAddress ||
        oldWidget.repository != widget.repository ||
        _normalizeScopeId(oldWidget.accountId) !=
            _normalizeScopeId(widget.accountId) ||
        _normalizeScopeId(oldWidget.conversationId) !=
            _normalizeScopeId(widget.conversationId)) {
      unawaited(_load(allowSetState: false));
    }
  }

  void _subscribeReconnect() {
    final stream = widget.connectEvents ?? AppDependencies.socket.connectEvents;
    _reconnectSub = stream.listen((_) {
      if (!mounted) return;
      unawaited(_load(silent: _state != null));
    });
  }

  @override
  void dispose() {
    _reconnectSub?.cancel();
    super.dispose();
  }

  Future<PermissionModeFetchResult> _fetchCurrent() async {
    final repo = widget.repository;
    final accountId = _effectiveAccountId;
    final conversationId = _effectiveConversationId;
    if (repo is AccountAwarePermissionModeRepository) {
      return repo.fetchForAccount(
        address: widget.serverAddress,
        provider: widget.provider,
        accountId: accountId,
        conversationId: conversationId,
      );
    }
    if (widget.provider == 'agy' &&
        identical(repo, AppDependencies.permissionMode)) {
      return _fetchAgyPermissionMode(
        address: widget.serverAddress,
        accountId: accountId,
        conversationId: conversationId,
      );
    }
    final state = await repo.fetch(
      address: widget.serverAddress,
      provider: widget.provider,
    );
    return PermissionModeFetchResult(state: state);
  }

  Future<String?> _saveCurrent(bool fullAccess) {
    final repo = widget.repository;
    final accountId = _effectiveAccountId;
    final conversationId = _effectiveConversationId;
    if (repo is AccountAwarePermissionModeRepository) {
      return repo.saveForAccount(
        address: widget.serverAddress,
        provider: widget.provider,
        fullAccess: fullAccess,
        accountId: accountId,
        conversationId: conversationId,
      );
    }
    if (widget.provider == 'agy' &&
        identical(repo, AppDependencies.permissionMode)) {
      return _saveAgyPermissionMode(
        address: widget.serverAddress,
        fullAccess: fullAccess,
        accountId: accountId,
        conversationId: conversationId,
      );
    }
    return repo.save(
      address: widget.serverAddress,
      provider: widget.provider,
      fullAccess: fullAccess,
    );
  }

  Future<void> _load({bool silent = false, bool allowSetState = true}) async {
    final seq = ++_loadSeq;
    if (!silent) {
      void reset() {
        _loading = true;
        _failed = false;
        _state = null;
        _errorMessage = null;
        _resolvedAccountId = null;
      }

      if (allowSetState) {
        setState(reset);
      } else {
        reset();
      }
    }
    PermissionModeFetchResult result;
    try {
      result = await _fetchCurrent();
    } catch (_) {
      result = const PermissionModeFetchResult(
        error: 'Không đọc được quyền từ máy chủ',
      );
    }
    if (!mounted || seq != _loadSeq) return;
    setState(() {
      _loading = false;
      if (result.state != null || !silent) {
        _state = result.state;
        _failed = result.state == null;
        _errorMessage = result.state == null
            ? _normalizeScopeId(result.error)
            : null;
        _resolvedAccountId = result.state == null
            ? null
            : _normalizeScopeId(result.accountId);
      }
    });
  }

  Future<void> _select(bool fullAccess) async {
    final current = _state;
    if (_saving || current == null || !current.editable) return;
    if (fullAccess == current.fullAccess) return;
    final seq = ++_loadSeq;
    setState(() => _saving = true);
    String? error;
    try {
      error = await _saveCurrent(fullAccess);
    } catch (_) {
      error = 'Không kết nối được máy chủ. Thử lại sau.';
    }
    if (!mounted || seq != _loadSeq) return;
    if (error != null) {
      setState(() => _saving = false);
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(error), backgroundColor: context.scheme.error),
      );
      // Đối soát lại sau lỗi để hiển thị đúng trạng thái thật từ máy chủ.
      unawaited(_load(silent: true));
      return;
    }
    // Máy chủ đã nhận: đọc lại để hiển thị đúng giá trị đang lưu.
    final reconcileSeq = ++_loadSeq;
    PermissionModeFetchResult confirmed;
    try {
      confirmed = await _fetchCurrent();
    } catch (_) {
      confirmed = const PermissionModeFetchResult();
    }
    if (!mounted || reconcileSeq != _loadSeq) return;
    setState(() {
      _saving = false;
      if (confirmed.state != null) {
        _state = confirmed.state;
        _failed = false;
        _errorMessage = null;
        _resolvedAccountId = _normalizeScopeId(confirmed.accountId);
      } else if (_normalizeScopeId(confirmed.error) != null) {
        _state = null;
        _failed = true;
        _errorMessage = _normalizeScopeId(confirmed.error);
        _resolvedAccountId = null;
      } else {
        _state = current.withFullAccess(fullAccess);
      }
    });
  }

  Widget _buildChild(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    if (_loading) {
      return const SizedBox(
        key: ValueKey('permission-mode-loading'),
        width: 32,
        height: 32,
        child: Center(child: ThrottledSpinner(size: 14, strokeWidth: 2)),
      );
    }
    if (_failed || _state == null) {
      final serverErr = _errorMessage;
      if (serverErr != null && serverErr.isNotEmpty) {
        return Tooltip(
          key: ValueKey('permission-mode-error-$serverErr'),
          message: '$serverErr. Bấm để thử lại',
          child: InkWell(
            key: const Key('permission-mode-retry'),
            borderRadius: BorderRadius.circular(8),
            onTap: _load,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              decoration: BoxDecoration(
                color: scheme.errorContainer.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: scheme.error.withValues(alpha: 0.55),
                  width: 0.8,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.shield_outlined, size: 15, color: scheme.error),
                  const SizedBox(width: 4),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 160),
                    child: Text(
                      serverErr,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelSmall?.copyWith(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: scheme.error,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      }
      return IconButton(
        key: const Key('permission-mode-retry'),
        tooltip: 'Không đọc được quyền. Bấm để thử lại',
        onPressed: _load,
        icon: Icon(Icons.shield_outlined, size: 18, color: scheme.error),
      );
    }

    final state = _state!;
    final full = state.fullAccess;
    final color = full ? context.status.warning : scheme.onSurfaceVariant;
    final label = full ? 'Toàn quyền' : 'Hỏi';
    final agyAccount = _resolvedAccountId ?? _effectiveAccountId;
    final isSandboxAgy =
        widget.provider == 'agy' && _isSandboxAccountId(agyAccount);
    final tooltip = !state.editable
        ? 'Quyền ${widget.provider} chỉ đọc ($label)'
        : widget.provider == 'agy'
        ? isSandboxAgy
              ? 'Quyền agy sandbox ($agyAccount): $label'
              : 'Quyền agy (cài đặt toàn cục, dùng chung với Antigravity IDE): $label'
        : widget.provider == 'codex'
        ? 'Quyền Codex (ChatGPT): $label'
        : widget.provider == 'opencode'
        ? 'Quyền opencode: $label'
        : 'Quyền dùng tool: $label';

    final face = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_saving)
          const ThrottledSpinner(size: 14, strokeWidth: 2)
        else
          Icon(
            full ? Icons.verified_user_rounded : Icons.shield_outlined,
            key: const Key('permission-mode-icon'),
            size: 18,
            color: color,
          ),
      ],
    );

    if (!state.editable) {
      return Tooltip(
        key: ValueKey('permission-mode-ro-${widget.provider}-$agyAccount'),
        message: tooltip,
        child: Padding(
          key: Key('permission-mode-chip-${widget.provider}'),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          child: face,
        ),
      );
    }

    return PopupMenuButton<bool>(
      key: Key('permission-mode-chip-${widget.provider}'),
      tooltip: tooltip,
      enabled: !_saving,
      onSelected: _select,
      itemBuilder: (_) => [
        CheckedPopupMenuItem<bool>(
          key: const Key('permission-mode-ask'),
          value: false,
          checked: !full,
          child: const Text('Hỏi trước khi dùng tool'),
        ),
        CheckedPopupMenuItem<bool>(
          key: const Key('permission-mode-full'),
          value: true,
          checked: full,
          child: const Text('Toàn quyền (không hỏi từng lệnh)'),
        ),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        child: face,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final child = _buildChild(context);
    if (reduceMotionOf(context)) return child;
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 160),
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      child: child,
    );
  }
}

extension on PermissionModeState {
  PermissionModeState withFullAccess(bool full) =>
      PermissionModeState(fullAccess: full, editable: editable);
}
