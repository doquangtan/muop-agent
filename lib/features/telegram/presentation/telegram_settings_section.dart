import 'dart:async';
import 'dart:math';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/bot_settings/presentation/bot_settings_widgets.dart';
import 'package:muop_agent/features/chat/presentation/model_select_fields.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/telegram/domain/telegram_entities.dart';
import 'package:muop_agent/features/telegram/domain/telegram_repository.dart';

/// Model mặc định của bot (khớp `DEFAULT_MODEL` ở server, cùng mặc định với Zalo Bot)
const String kTelegramDefaultModel = 'claude-cli:claude-sonnet-5-5';

/// Độ dài secret webhook tạo ở UI (Telegram chấp nhận 1..256 ký tự)
const int _secretLength = 40;
const String _secretAlphabet =
    'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-';

/// Tạo secret ngẫu nhiên an toàn cho `secret_token` của Telegram
String generateTelegramSecret([Random? random]) {
  final rng = random ?? Random.secure();
  return List.generate(
    _secretLength,
    (_) => _secretAlphabet[rng.nextInt(_secretAlphabet.length)],
  ).join();
}

/// URL công khai hợp lệ: bắt đầu bằng https:// và không có khoảng trắng
bool isValidTelegramUrl(String raw) {
  final url = raw.trim();
  return url.startsWith('https://') &&
      url.length > 'https://'.length &&
      !url.contains(RegExp(r'\s'));
}

/// Secret theo Telegram: 1..256 ký tự, chỉ chữ cái không dấu, số, `_` và `-`
bool isValidTelegramSecret(String raw) {
  final s = raw.trim();
  return RegExp(r'^[A-Za-z0-9_-]{1,256}$').hasMatch(s);
}

/// Mục Telegram Bot trong màn Cài đặt: BOT_TOKEN, URL, webhook, và danh sách người dùng được phép tương tác.
/// Chỉ người được bật "Cho phép" mới có prompt được xử lý; người khác chỉ được ghi nhận.
/// Trạng thái chỉ đổi khi máy chủ trả lời; sau mỗi thao tác tải lại trạng thái để đối soát.
class TelegramBotSettingsSection extends StatefulWidget {
  const TelegramBotSettingsSection({
    super.key,
    required this.serverAddress,
    this.repository,
    this.metaLoader,
    this.updates,
  });

  final String serverAddress;

  /// Sự kiện `telegram:update` của server (có người dùng mới). Mặc định lấy từ socket chung.
  final Stream<dynamic>? updates;

  /// Mặc định dùng repository chung; test truyền bản giả
  final TelegramBotRepository? repository;

  /// Danh sách model của server (`GET /api/meta`); test truyền bản giả
  final Future<ServerMeta?> Function(String address)? metaLoader;

  @override
  State<TelegramBotSettingsSection> createState() =>
      _TelegramBotSettingsSectionState();
}

class _TelegramBotSettingsSectionState extends State<TelegramBotSettingsSection>
    with AutomaticKeepAliveClientMixin {
  /// Giữ state khi chuyển sang tab khác: token/URL đang nhập (chưa lưu) không bị mất
  @override
  bool get wantKeepAlive => true;

  TelegramBotRepository get _repo =>
      widget.repository ?? AppDependencies.telegramBot;

  Future<ServerMeta?> _loadMeta(String address) => widget.metaLoader != null
      ? widget.metaLoader!(address)
      : AppDependencies.sessions.fetchRemoteMeta(address);

  ServerMeta? _meta;

  StreamSubscription<dynamic>? _updateSub;

  final _tokenCtrl = TextEditingController();
  final _urlCtrl = TextEditingController();
  final _secretCtrl = TextEditingController();

  /// Model dùng cho các lượt (id đầy đủ, có mức), chọn từ danh sách của server
  String _model = kTelegramDefaultModel;

  TelegramBotState _state = TelegramBotState.empty;
  bool _loading = true;
  String? _loadError;
  bool _initialized = false;

  bool _savingConfig = false;
  bool _settingWebhook = false;

  /// Đang gọi `getMe` để lấy tên bot
  bool _refreshingBot = false;

  /// Mã người dùng đang đổi quyền (có spinner trên dòng đó)
  String? _allowingUserId;

  String? _message;
  bool _messageIsError = false;

  bool get _busy =>
      _savingConfig || _settingWebhook || _refreshingBot || _allowingUserId != null;

  bool get _canSetWebhook =>
      !_busy &&
      isValidTelegramUrl(_urlCtrl.text) &&
      (_state.hasToken || _tokenCtrl.text.trim().isNotEmpty) &&
      isValidTelegramSecret(_secretCtrl.text);

  @override
  void initState() {
    super.initState();
    _urlCtrl.addListener(_refresh);
    _tokenCtrl.addListener(_refresh);
    _secretCtrl.addListener(_refresh);
    // Có người dùng mới nhắn tin: tải lại để danh sách hiện ngay (đối soát với server)
    final updates =
        widget.updates ?? AppDependencies.socket.on('telegram:update');
    _updateSub = updates.listen((_) {
      if (mounted) _reload(silent: true);
    });
    _reload().then((_) {
      // Đã có token nhưng chưa có thông tin bot (lưu trước khi có mục này): lấy một lần khi mở màn hình
      if (mounted && _state.hasToken && _state.bot == null && _loadError == null) {
        _refreshBot();
      }
    });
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
    final res = results[0] as TelegramBotState;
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
        _model = res.model.isEmpty ? kTelegramDefaultModel : res.model;
        _secretCtrl.text = res.secret.isNotEmpty
            ? res.secret
            : generateTelegramSecret();
      }
    });
  }

  void _showMessage(String text, {bool error = false}) {
    setState(() {
      _message = text;
      _messageIsError = error;
    });
  }

  /// Lấy tên bot bằng `getMe` trên máy chủ. Trạng thái bot chỉ đổi khi máy chủ trả lời, rồi đối soát bằng state.
  Future<void> _refreshBot() async {
    if (_busy) return;
    setState(() => _refreshingBot = true);
    final res = await _repo.refreshBot(widget.serverAddress);
    if (!mounted) return;
    setState(() => _refreshingBot = false);
    if (res.error.isNotEmpty && !res.ok) {
      _showMessage(res.error, error: true);
    }
    await _reload(silent: true);
  }

  Future<void> _saveConfig() async {
    if (_busy) return;
    final tokenTyped = _tokenCtrl.text.trim().isNotEmpty;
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
    // Token mới làm thông tin bot cũ không còn đúng: lấy lại tên bot
    if (tokenTyped && res.ok && mounted) await _refreshBot();
  }

  Future<void> _setWebhook() async {
    if (!_canSetWebhook) return;
    final tokenTyped = _tokenCtrl.text.trim().isNotEmpty;
    setState(() {
      _settingWebhook = true;
      _message = null;
    });
    // Server dùng BOT_TOKEN đã lưu: lưu token vừa nhập trước khi đặt webhook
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
          'Đã đăng ký webhook nhưng Telegram chưa gọi được endpoint: ${v.hint}',
          error: true,
        );
      } else {
        _showMessage('Đã đặt webhook: ${res.registeredUrl}');
      }
    }
    await _reload(silent: true);
    if (tokenTyped && mounted) await _refreshBot();
  }

  Future<void> _toggleAllowed(TelegramUser user) async {
    if (_busy) return;
    setState(() {
      _allowingUserId = user.userId;
      _message = null;
    });
    final res = await _repo.setUserAllowed(
      widget.serverAddress,
      userId: user.userId,
      allowed: !user.allowed,
    );
    if (!mounted) return;
    setState(() => _allowingUserId = null);
    if (res.error.isNotEmpty && !res.ok) {
      _showMessage(res.error, error: true);
    }
    await _reload(silent: true);
  }

  void _regenerateSecret() {
    if (_settingWebhook) return;
    _secretCtrl.text = generateTelegramSecret();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    if (_loading) {
      return const Center(child: ThrottledSpinner(size: 36, strokeWidth: 4));
    }
    if (_loadError != null) {
      return BotErrorView(message: _loadError!, onRetry: () => _reload());
    }
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final muted = textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    final url = _urlCtrl.text.trim();
    final previewEndpoint = isValidTelegramUrl(url)
        ? '${url.replaceAll(RegExp(r'/+$'), '')}/api/telegram/webhook'
        : '';

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
      children: [
        Text('Telegram Bot', style: textTheme.titleMedium),
        const SizedBox(height: 4),
        Text(
          'Nhận tin nhắn riêng qua webhook. Chỉ chat riêng với bot được xử lý, nhóm bị bỏ qua. '
          'Chỉ người được cho phép ở mục bên dưới mới có prompt chạy; kết quả gửi lại dạng HTML.',
          style: muted,
        ),
        const SizedBox(height: 16),
        BotPanel(
          title: 'Cấu hình bot',
          children: [
            BotIdentityBlock(
              keyPrefix: 'telegram',
              hasToken: _state.hasToken,
              refreshing: _refreshingBot,
              name: _state.bot?.label,
              detail: _state.bot?.detail,
              busy: _busy,
              onRefresh: _refreshBot,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _tokenCtrl,
              obscureText: true,
              enabled: !_busy,
              decoration: InputDecoration(
                labelText: 'BOT_TOKEN',
                hintText: _state.hasToken
                    ? 'Đã lưu (${_state.tokenHint}). Nhập để thay.'
                    : 'Nhập token từ @BotFather',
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
                    ? 'Telegram chỉ gọi được địa chỉ https công khai (không localhost, không IP nội bộ).'
                    : 'Webhook: $previewEndpoint',
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            ModelSelectFields(
              keyPrefix: 'telegram',
              labelText: 'Model cho các lượt',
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
              child: BotBusyButton(
                key: const ValueKey('telegram-save-config'),
                busy: _savingConfig,
                busyLabel: 'Đang lưu…',
                label: 'Lưu cấu hình',
                onPressed: _busy ? null : _saveConfig,
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        BotPanel(
          title: 'Webhook',
          children: [
            TextField(
              controller: _secretCtrl,
              enabled: !_settingWebhook,
              decoration: InputDecoration(
                labelText: 'Webhook token (secret_token)',
                helperText:
                    'Telegram gửi lại giá trị này trong header X-Telegram-Bot-Api-Secret-Token.',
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
              child: BotBusyButton(
                key: const ValueKey('telegram-set-webhook'),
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
                  'Nhập BOT_TOKEN, URL https và webhook token (1–256 ký tự chữ, số, _ hoặc -).',
                  style: muted,
                ),
              ),
            if (_state.registeredUrl.isNotEmpty) ...[
              const SizedBox(height: 10),
              Text('Đang đăng ký: ${_state.registeredUrl}', style: muted),
              if (_state.verification != null)
                Text(
                  _state.verification!.ok
                      ? 'Telegram kiểm tra endpoint: thành công.'
                      : 'Telegram kiểm tra endpoint: ${_state.verification!.hint}',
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
        BotPanel(
          title: 'Người dùng nhắn tin riêng',
          trailing: IconButton(
            tooltip: 'Tải lại',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: _busy ? null : () => _reload(),
          ),
          children: [
            if (_state.workspaceRoot.isEmpty)
              Text(
                'Chưa chọn thư mục project: người dùng được phép chưa thể chạy lượt.',
                style: muted,
              ),
            if (_state.users.isEmpty)
              Text(
                'Chưa có người dùng nào. Mở chat riêng với bot trên Telegram và gửi một tin; '
                'người đó sẽ xuất hiện ở đây để bạn cho phép.',
                style: muted,
              ),
            for (final user in _state.users) ...[
              _UserTile(
                user: user,
                saving: _allowingUserId == user.userId,
                enabled: !_busy,
                onToggle: () => _toggleAllowed(user),
              ),
              const SizedBox(height: 4),
            ],
          ],
        ),
        if (_message != null) ...[
          const SizedBox(height: 12),
          Text(
            _message!,
            key: const ValueKey('telegram-message'),
            style: textTheme.bodySmall?.copyWith(
              color: _messageIsError ? scheme.error : context.status.success,
            ),
          ),
        ],
      ],
    );
  }
}

/// Một người dùng và công tắc "Cho phép". Khi đang đổi quyền hiện spinner tại chỗ, công tắc bị khóa.
class _UserTile extends StatelessWidget {
  const _UserTile({
    required this.user,
    required this.saving,
    required this.enabled,
    required this.onToggle,
  });

  final TelegramUser user;
  final bool saving;
  final bool enabled;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final detail = [
      if (user.username.isNotEmpty) '@${user.username}',
      user.userId,
      '${user.messageCount} tin',
    ].join(' · ');
    return ListTile(
      key: ValueKey('telegram-user-${user.userId}'),
      dense: true,
      contentPadding: EdgeInsets.zero,
      title: Text(user.label, style: textTheme.bodyMedium),
      subtitle: Text(
        user.allowed ? '$detail · đang được phép' : '$detail · chưa được phép',
        style: textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
      ),
      trailing: AnimatedSwitcher(
        duration: const Duration(milliseconds: 180),
        child: saving
            ? const ThrottledSpinner(
                key: ValueKey('spinner'),
                size: 18,
                strokeWidth: 2,
              )
            : Switch(
                key: ValueKey('telegram-allow-${user.userId}'),
                value: user.allowed,
                onChanged: enabled ? (_) => onToggle() : null,
              ),
      ),
    );
  }
}
