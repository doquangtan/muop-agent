import 'dart:async';
import 'dart:math';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/chat/presentation/model_select_fields.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/zalobot/domain/zalobot_entities.dart';
import 'package:muop_agent/features/zalobot/domain/zalobot_repository.dart';

/// Model mặc định của nhóm (khớp `DEFAULT_MODEL` ở server)
const String kZaloDefaultModel = 'claude-cli:claude-sonnet-5-5';

/// Độ dài secret webhook tạo ở UI (Zalo chấp nhận 8..256 ký tự)
const int _secretLength = 40;
const String _secretAlphabet =
    'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';

/// Tạo secret ngẫu nhiên an toàn cho webhook
String generateZaloSecret([Random? random]) {
  final rng = random ?? Random.secure();
  return List.generate(
    _secretLength,
    (_) => _secretAlphabet[rng.nextInt(_secretAlphabet.length)],
  ).join();
}

/// URL công khai hợp lệ: bắt đầu bằng https:// và không có khoảng trắng
bool isValidZaloUrl(String raw) {
  final url = raw.trim();
  return url.startsWith('https://') &&
      url.length > 'https://'.length &&
      !url.contains(RegExp(r'\s'));
}

/// Secret đủ độ dài và chỉ gồm ký tự ASCII in được
bool isValidZaloSecret(String raw) {
  final s = raw.trim();
  return s.length >= 8 && s.length <= 256 && RegExp(r'^\S+$').hasMatch(s);
}

/// Mục Zalo Bot trong màn Cài đặt: BOT_TOKEN, URL, webhook, nhóm và user nhận xử lý prompt.
/// Nút "Set webhook" chỉ bật khi đã có BOT_TOKEN và URL https. Trạng thái chỉ đổi khi máy chủ trả lời;
/// sau mỗi thao tác tải lại trạng thái từ máy chủ để đối soát.
class ZaloBotSettingsSection extends StatefulWidget {
  const ZaloBotSettingsSection({
    super.key,
    required this.serverAddress,
    this.repository,
    this.metaLoader,
    this.updates,
  });

  /// Sự kiện `zalobot:update` của server (có nhóm/user mới từ webhook). Mặc định lấy từ socket chung.
  final Stream<dynamic>? updates;

  final String serverAddress;

  /// Mặc định dùng repository chung; test truyền bản giả
  final ZaloBotRepository? repository;

  /// Danh sách model của server (`GET /api/meta`); test truyền bản giả
  final Future<ServerMeta?> Function(String address)? metaLoader;

  @override
  State<ZaloBotSettingsSection> createState() => _ZaloBotSettingsSectionState();
}

class _ZaloBotSettingsSectionState extends State<ZaloBotSettingsSection> {
  ZaloBotRepository get _repo => widget.repository ?? AppDependencies.zaloBot;

  Future<ServerMeta?> _loadMeta(String address) => widget.metaLoader != null
      ? widget.metaLoader!(address)
      : AppDependencies.sessions.fetchRemoteMeta(address);

  /// Danh sách model và nhãn/mức lấy từ server; rỗng nếu chưa tải được
  ServerMeta? _meta;

  StreamSubscription<dynamic>? _updateSub;

  final _tokenCtrl = TextEditingController();
  final _urlCtrl = TextEditingController();

  /// Model của nhóm (id đầy đủ, có mức), chọn từ danh sách của server
  String _model = kZaloDefaultModel;
  final _secretCtrl = TextEditingController();

  ZaloBotState _state = ZaloBotState.empty;
  bool _loading = true;
  String? _loadError;
  bool _initialized = false;

  bool _savingConfig = false;
  bool _settingWebhook = false;

  /// Khóa "chatId|userId" của dòng đang lưu lựa chọn (có spinner trên dòng đó)
  String? _selectingKey;

  String? _message;
  bool _messageIsError = false;

  bool get _busy => _savingConfig || _settingWebhook || _selectingKey != null;

  bool get _canSetWebhook =>
      !_busy &&
      isValidZaloUrl(_urlCtrl.text) &&
      (_state.hasToken || _tokenCtrl.text.trim().isNotEmpty) &&
      isValidZaloSecret(_secretCtrl.text);

  @override
  void initState() {
    super.initState();
    _urlCtrl.addListener(_refresh);
    _tokenCtrl.addListener(_refresh);
    _secretCtrl.addListener(_refresh);
    // Webhook nhận tin nhóm mới: tải lại trạng thái để nhóm/user hiện ngay (đối soát với server)
    final updates =
        widget.updates ?? AppDependencies.socket.on('zalobot:update');
    _updateSub = updates.listen((_) {
      if (mounted) _reload(silent: true);
    });
    _reload();
  }

  @override
  void dispose() {
    _updateSub?.cancel();
    _tokenCtrl.dispose();
    _urlCtrl.dispose();
    _secretCtrl.dispose();
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  /// Tải trạng thái từ máy chủ. Lần đầu điền các ô; sau đó không ghi đè nội dung người dùng đang nhập.
  Future<void> _reload({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _loading = true;
        _loadError = null;
      });
    }
    final results = await Future.wait([
      _repo.fetchState(widget.serverAddress),
      _loadMeta(widget.serverAddress),
    ]);
    final res = results[0] as ZaloBotState;
    final meta = results[1] as ServerMeta?;
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (res.error.isNotEmpty && !res.ok) {
        _loadError = res.error;
        return;
      }
      _state = res;
      _meta = meta;
      if (!_initialized) {
        _initialized = true;
        _urlCtrl.text = res.url;
        _model = res.model.isEmpty ? kZaloDefaultModel : res.model;
        _secretCtrl.text = res.secret.isNotEmpty
            ? res.secret
            : generateZaloSecret();
      }
    });
  }

  void _showMessage(String text, {bool error = false}) {
    setState(() {
      _message = text;
      _messageIsError = error;
    });
  }

  Future<void> _saveConfig() async {
    if (_busy) return;
    setState(() {
      _savingConfig = true;
      _message = null;
    });
    final res = await _repo.saveConfig(
      widget.serverAddress,
      token: _tokenCtrl.text.trim(),
      url: _urlCtrl.text.trim(),
      model: _model,
    );
    if (!mounted) return;
    setState(() => _savingConfig = false);
    if (res.error.isNotEmpty && !res.ok) {
      _showMessage(res.error, error: true);
    } else {
      _tokenCtrl.clear();
      _showMessage('Đã lưu cấu hình.');
    }
    await _reload(silent: true);
  }

  Future<void> _setWebhook() async {
    if (!_canSetWebhook) return;
    setState(() {
      _settingWebhook = true;
      _message = null;
    });
    // Server dùng BOT_TOKEN đã lưu: lưu token vừa nhập trước khi gọi setWebhook
    if (_tokenCtrl.text.trim().isNotEmpty) {
      final saved = await _repo.saveConfig(
        widget.serverAddress,
        token: _tokenCtrl.text.trim(),
        url: _urlCtrl.text.trim(),
        model: _model,
      );
      if (!mounted) return;
      if (saved.error.isNotEmpty && !saved.ok) {
        setState(() => _settingWebhook = false);
        _showMessage(saved.error, error: true);
        await _reload(silent: true);
        return;
      }
      _tokenCtrl.clear();
    }
    final res = await _repo.setWebhook(
      widget.serverAddress,
      url: _urlCtrl.text.trim(),
      secret: _secretCtrl.text.trim(),
    );
    if (!mounted) return;
    setState(() => _settingWebhook = false);
    if (!res.ok) {
      _showMessage(
        res.error.isEmpty ? 'Không đặt được webhook' : res.error,
        error: true,
      );
    } else {
      final v = res.verification;
      if (v != null && !v.ok) {
        _showMessage(
          'Đã đăng ký webhook nhưng Zalo chưa kiểm tra được endpoint: ${v.hint}',
          error: true,
        );
      } else {
        _showMessage('Đã đặt webhook: ${res.registeredUrl}');
      }
    }
    await _reload(silent: true);
  }

  Future<void> _selectUser(String chatId, String userId) async {
    if (_busy) return;
    var current = '';
    for (final g in _state.groups) {
      if (g.chatId == chatId) current = g.selectedUserId;
    }
    // Bấm lại user đang chọn = bỏ chọn
    final target = current == userId ? '' : userId;
    setState(() {
      _selectingKey = '$chatId|$userId';
      _message = null;
    });
    final res = await _repo.selectUser(
      widget.serverAddress,
      chatId: chatId,
      userId: target,
    );
    if (!mounted) return;
    setState(() => _selectingKey = null);
    if (res.error.isNotEmpty && !res.ok) {
      _showMessage(res.error, error: true);
    }
    await _reload(silent: true);
  }

  void _regenerateSecret() {
    if (_settingWebhook) return;
    _secretCtrl.text = generateZaloSecret();
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Center(child: ThrottledSpinner(size: 36, strokeWidth: 4));
    }
    if (_loadError != null) {
      return _ErrorView(message: _loadError!, onRetry: () => _reload());
    }
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final muted = textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    final url = _urlCtrl.text.trim();
    final previewEndpoint = isValidZaloUrl(url)
        ? '${url.replaceAll(RegExp(r'/+$'), '')}/api/zalobot/webhook'
        : '';

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
      children: [
        Text('Zalo Bot', style: textTheme.titleMedium),
        const SizedBox(height: 4),
        Text(
          'Nhận tin nhắn nhóm Zalo qua webhook. Mỗi nhóm có thư mục ZaloBot_<id> trong thư mục project; '
          'chỉ user được chọn có prompt được xử lý, kết quả gửi lại vào nhóm dạng markdown.',
          style: muted,
        ),
        const SizedBox(height: 16),
        _Panel(
          title: 'Cấu hình bot',
          children: [
            TextField(
              controller: _tokenCtrl,
              obscureText: true,
              enabled: !_busy,
              decoration: InputDecoration(
                labelText: 'BOT_TOKEN',
                hintText: _state.hasToken
                    ? 'Đã lưu (${_state.tokenHint}). Nhập để thay.'
                    : 'Nhập BOT_TOKEN từ Zalo Bot Platform',
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _urlCtrl,
              enabled: !_busy,
              keyboardType: TextInputType.url,
              decoration: InputDecoration(
                labelText: 'URL công khai (https)',
                hintText: 'https://ten-mien-cua-ban.example',
                helperText: previewEndpoint.isEmpty
                    ? 'Zalo chỉ gọi được địa chỉ https công khai (không localhost, không IP nội bộ).'
                    : 'Webhook: $previewEndpoint',
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            ModelSelectFields(
              keyPrefix: 'zalobot',
              labelText: 'Model cho nhóm',
              availableModels: [
                if (_meta != null && !_meta!.availableModels.contains(_model))
                  _model,
                ...?_meta?.availableModels,
              ],
              modelLabels: _meta?.modelLabels ?? const {},
              effortLevels: _meta?.effortLevels ?? const [],
              selectedModel: _model,
              enabled: !_busy,
              onChanged: (id) => setState(() => _model = id),
            ),
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerRight,
              child: _BusyButton(
                key: const ValueKey('zalobot-save-config'),
                busy: _savingConfig,
                busyLabel: 'Đang lưu…',
                label: 'Lưu cấu hình',
                onPressed: _busy ? null : _saveConfig,
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        _Panel(
          title: 'Webhook',
          children: [
            TextField(
              controller: _secretCtrl,
              enabled: !_settingWebhook,
              decoration: InputDecoration(
                labelText: 'Webhook token (secret)',
                helperText: 'Zalo gửi lại giá trị này trong header X-Bot-Api-Secret-Token.',
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                  tooltip: 'Tạo mới',
                  icon: const Icon(Icons.autorenew_rounded),
                  onPressed: _settingWebhook ? null : _regenerateSecret,
                ),
              ),
            ),
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerRight,
              child: _BusyButton(
                key: const ValueKey('zalobot-set-webhook'),
                busy: _settingWebhook,
                busyLabel: 'Đang đặt webhook…',
                label: 'Set webhook',
                onPressed: _canSetWebhook ? _setWebhook : null,
                tonal: true,
              ),
            ),
            if (!_canSetWebhook && !_busy)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  'Nhập BOT_TOKEN và URL https, rồi mới đặt được webhook.',
                  style: muted,
                ),
              ),
            if (_state.registeredUrl.isNotEmpty) ...[
              const SizedBox(height: 10),
              Text('Đang đăng ký: ${_state.registeredUrl}', style: muted),
              if (_state.verification != null)
                Text(
                  _state.verification!.ok
                      ? 'Zalo kiểm tra endpoint: thành công.'
                      : 'Zalo kiểm tra endpoint: ${_state.verification!.hint}',
                  style: muted?.copyWith(
                    color: _state.verification!.ok
                        ? context.status.success
                        : scheme.error,
                  ),
                ),
            ],
          ],
        ),
        const SizedBox(height: 12),
        _Panel(
          title: 'Chat riêng với bot',
          trailing: IconButton(
            tooltip: 'Tải lại',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: _busy ? null : () => _reload(),
          ),
          children: [
            if (_state.workspaceRoot.isEmpty)
              Text(
                'Chưa chọn thư mục project: nhóm chưa thể tạo thư mục ZaloBot_<id>.',
                style: muted,
              ),
            if (_state.groups.isEmpty)
              Text(
                'Chưa có nhóm nào. Sau khi đặt webhook, thêm bot vào nhóm Zalo và gửi một tin nhắn; '
                'nhóm sẽ xuất hiện ở đây.',
                style: muted,
              ),
            for (final group in _state.groups) ...[
              _GroupTile(
                group: group,
                selectingKey: _selectingKey,
                enabled: !_busy,
                onSelect: (userId) => _selectUser(group.chatId, userId),
              ),
              const SizedBox(height: 8),
            ],
          ],
        ),
        if (_message != null) ...[
          const SizedBox(height: 12),
          Text(
            _message!,
            key: const ValueKey('zalobot-message'),
            style: textTheme.bodySmall?.copyWith(
              color: _messageIsError ? scheme.error : context.status.success,
            ),
          ),
        ],
      ],
    );
  }
}

class _Panel extends StatelessWidget {
  const _Panel({required this.title, required this.children, this.trailing});

  final String title;
  final List<Widget> children;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(child: Text(title, style: textTheme.titleSmall)),
                ?trailing,
              ],
            ),
            const SizedBox(height: 8),
            ...children,
          ],
        ),
      ),
    );
  }
}

/// Nút có trạng thái bận: spinner và nhãn "Đang …" ngay khi bấm, nút bị khóa
class _BusyButton extends StatelessWidget {
  const _BusyButton({
    super.key,
    required this.busy,
    required this.busyLabel,
    required this.label,
    required this.onPressed,
    this.tonal = false,
  });

  final bool busy;
  final String busyLabel;
  final String label;
  final VoidCallback? onPressed;
  final bool tonal;

  @override
  Widget build(BuildContext context) {
    final content = AnimatedSwitcher(
      duration: const Duration(milliseconds: 180),
      child: busy
          ? Row(
              key: const ValueKey('busy'),
              mainAxisSize: MainAxisSize.min,
              children: [
                const ThrottledSpinner(size: 14, strokeWidth: 2),
                const SizedBox(width: 8),
                Text(busyLabel),
              ],
            )
          : Text(label, key: const ValueKey('idle')),
    );
    return tonal
        ? FilledButton.tonal(onPressed: busy ? null : onPressed, child: content)
        : FilledButton(onPressed: busy ? null : onPressed, child: content);
  }
}

class _GroupTile extends StatelessWidget {
  const _GroupTile({
    required this.group,
    required this.selectingKey,
    required this.enabled,
    required this.onSelect,
  });

  final ZaloGroup group;
  final String? selectingKey;
  final bool enabled;
  final ValueChanged<String> onSelect;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final muted = textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    final convLine = group.conversationId.isEmpty
        ? 'Chưa có conversation: tạo khi nhận prompt đầu tiên.'
        : 'Conversation: ${group.conversationId}';
    // Material (không DecoratedBox) để ListTile bên trong vẽ được hiệu ứng nhấn
    return Material(
      color: scheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              group.chatType == 'PRIVATE'
                  ? 'Chat riêng ${group.chatId}'
                  : 'Nhóm ${group.chatId}',
              style: textTheme.titleSmall,
            ),
            const SizedBox(height: 2),
            Text(
              group.folderPath.isEmpty
                  ? 'Chưa có thư mục'
                  : 'Thư mục: ${group.folderPath}',
              style: muted,
            ),
            Text(convLine, style: muted),
            const SizedBox(height: 8),
            if (group.users.isEmpty)
              Text('Chưa có thành viên nào gửi tin.', style: muted)
            else ...[
              Text(
                'Chọn user nhận prompt (các user khác chỉ được ghi vào danh sách):',
                style: muted,
              ),
              for (final user in group.users)
                _UserRow(
                  user: user,
                  selected: user.userId == group.selectedUserId,
                  saving: selectingKey == '${group.chatId}|${user.userId}',
                  enabled: enabled,
                  onTap: () => onSelect(user.userId),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

class _UserRow extends StatelessWidget {
  const _UserRow({
    required this.user,
    required this.selected,
    required this.saving,
    required this.enabled,
    required this.onTap,
  });

  final ZaloUser user;
  final bool selected;
  final bool saving;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    return ListTile(
      key: ValueKey('zalo-user-${user.userId}'),
      dense: true,
      contentPadding: EdgeInsets.zero,
      enabled: enabled && !saving,
      onTap: enabled && !saving ? onTap : null,
      leading: saving
          ? const ThrottledSpinner(size: 18, strokeWidth: 2)
          : Icon(
              selected
                  ? Icons.radio_button_checked_rounded
                  : Icons.radio_button_unchecked_rounded,
              color: selected
                  ? context.status.success
                  : scheme.onSurfaceVariant,
            ),
      title: Text(user.label, style: textTheme.bodyMedium),
      subtitle: Text(
        '${user.userId} · ${user.messageCount} tin',
        style: textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
      ),
    );
  }
}

class _ErrorView extends StatelessWidget {
  const _ErrorView({required this.message, required this.onRetry});

  final String message;
  final Future<void> Function() onRetry;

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
            Text(message, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            OutlinedButton(onPressed: onRetry, child: const Text('Thử lại')),
          ],
        ),
      ),
    );
  }
}
