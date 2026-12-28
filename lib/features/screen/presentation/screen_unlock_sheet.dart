import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/screen/domain/remote_host_check.dart';
import 'package:muop_agent/features/screen/domain/screen_entities.dart';
import 'package:muop_agent/features/screen/domain/screen_repository.dart';

/// Cảnh báo khi kết nối tới máy chủ không phải loopback và không dùng HTTPS.
const String kUnencryptedPinWarningMessage =
    'Mã được gửi qua mạng không mã hóa, chỉ dùng trong mạng LAN tin cậy hoặc VPN';

/// Thời gian chờ sau phím đánh thức màn khóa trước khi gõ mã PIN (ms).
const int kUnlockWakeDelayMs = 300;

/// Trả về `true` khi địa chỉ máy chủ không phải loopback và không dùng HTTPS.
bool shouldWarnUnencryptedPinTransport(String serverAddress) {
  final trimmed = serverAddress.trim();
  if (trimmed.isEmpty) return false;
  final uri = Uri.tryParse(normalizeBaseUrl(trimmed));
  if (uri == null) return true;
  if (uri.scheme.toLowerCase() == 'https') return false;
  final host = extractServerHost(trimmed);
  if (host.isEmpty) return false;
  if (host == 'localhost' || host == '::1' || host.startsWith('127.')) {
    return false;
  }
  return true;
}

/// Dựng chuỗi sự kiện gửi tới `POST /api/screen/input` cho mở khóa màn hình:
/// 1) Nhấn-nhả phím đánh thức màn khóa (`Escape` hoặc `Space`) rồi chờ [wakeDelayMs] (300 ms).
/// 2) Gõ từng ký tự của mã PIN/mật khẩu (mỗi ký tự một sự kiện `text`).
/// 3) Nhấn-nhả phím `Enter`.
List<Map<String, dynamic>> buildUnlockPinEvents(
  String pin, {
  String wakeKey = 'Escape',
  int wakeDelayMs = kUnlockWakeDelayMs,
}) {
  final events = <Map<String, dynamic>>[
    <String, dynamic>{'type': 'key_down', 'key': wakeKey},
    <String, dynamic>{
      'type': 'key_up',
      'key': wakeKey,
      'delayMs': wakeDelayMs,
    },
  ];
  for (final rune in pin.runes) {
    events.add(<String, dynamic>{
      'type': 'text',
      'text': String.fromCharCode(rune),
    });
  }
  events.add(const <String, dynamic>{'type': 'key_down', 'key': 'Enter'});
  events.add(const <String, dynamic>{'type': 'key_up', 'key': 'Enter'});
  return events;
}

/// Mở bảng nhập mã PIN/mật khẩu mở khóa máy từ xa (chỉ mở khi người dùng chủ động bấm, quy tắc 00.8).
Future<void> showScreenUnlockSheet(
  BuildContext context, {
  required ScreenRepository repository,
  required String serverAddress,
  ValueChanged<ScreenStatus>? onStatusUpdated,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => ScreenUnlockSheet(
      repository: repository,
      serverAddress: serverAddress,
      onStatusUpdated: onStatusUpdated,
    ),
  );
}

/// Bảng nhập mã PIN/mật khẩu gửi tới màn hình khóa của máy chủ qua `POST /api/screen/input` (`secret: true`).
/// Không lưu mã PIN ở bất kỳ bộ nhớ bền vững hay state sống lâu nào và xóa ô nhập ngay sau khi gửi hoặc lỗi.
class ScreenUnlockSheet extends StatefulWidget {
  const ScreenUnlockSheet({
    super.key,
    required this.repository,
    required this.serverAddress,
    this.onStatusUpdated,
  });

  final ScreenRepository repository;
  final String serverAddress;
  final ValueChanged<ScreenStatus>? onStatusUpdated;

  @override
  State<ScreenUnlockSheet> createState() => _ScreenUnlockSheetState();
}

class _ScreenUnlockSheetState extends State<ScreenUnlockSheet> {
  final TextEditingController _pinController = TextEditingController();
  final FocusNode _pinFocus = FocusNode();

  bool _numericKeyboard = true;
  String _wakeKey = 'Escape';
  bool _sending = false;
  bool _sentSuccess = false;
  String _error = '';

  @override
  void dispose() {
    _pinController.clear();
    _pinController.dispose();
    _pinFocus.dispose();
    super.dispose();
  }

  String _formatError(Object error) {
    if (error is TimeoutException) {
      return 'Hết thời gian chờ gửi mã mở khóa tới máy chủ.';
    }
    if (error is StateError) {
      final msg = error.message.trim();
      if (msg.isNotEmpty) return msg;
    }
    return 'Không gửi được mã mở khóa tới máy chủ.';
  }

  Future<void> _submit() async {
    if (_sending) return;
    final pin = _pinController.text;
    if (pin.isEmpty) {
      setState(() {
        _error = 'Vui lòng nhập mã PIN hoặc mật khẩu.';
        _sentSuccess = false;
      });
      return;
    }

    final events = buildUnlockPinEvents(pin, wakeKey: _wakeKey);
    // Quy tắc 00.1 & 00.6: phản hồi bận ngay trong một khung hình và khóa nút chống bấm đúp
    setState(() {
      _sending = true;
      _sentSuccess = false;
      _error = '';
    });

    try {
      final latest = await widget.repository.sendSecretInput(
        events,
        secret: true,
      );
      // Xóa ô nhập NGAY sau khi gửi xong
      _pinController.clear();
      widget.onStatusUpdated?.call(latest);
      if (!mounted) return;
      setState(() {
        _sending = false;
        _sentSuccess = true;
        _error = '';
      });
    } catch (e) {
      // Xóa ô nhập NGAY khi xảy ra lỗi/timeout
      _pinController.clear();
      final message = _formatError(e);
      // Đối soát trạng thái thật từ máy chủ sau lỗi/timeout (quy tắc 00.4 & 00.5)
      try {
        final reconciled = await widget.repository.fetchStatus();
        widget.onStatusUpdated?.call(reconciled);
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        _sending = false;
        _sentSuccess = false;
        _error = message;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final statusColors = context.status;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = reduceMotionOf(context);
    final animDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 180);
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final showUnencryptedWarning = shouldWarnUnencryptedPinTransport(
      widget.serverAddress,
    );

    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(20, 4, 20, 20 + bottomInset),
        child: SingleChildScrollView(
          child: Column(
            key: const Key('screen-unlock-sheet'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.lock_outline_rounded,
                    size: 20,
                    color: scheme.primary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Nhập mã mở khóa',
                      style: textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    key: const Key('screen-unlock-close-btn'),
                    tooltip: 'Đóng',
                    visualDensity: VisualDensity.compact,
                    onPressed: _sending
                        ? null
                        : () => Navigator.of(context).maybePop(),
                    icon: const Icon(Icons.close_rounded, size: 20),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                'Hệ thống sẽ gửi phím đánh thức màn khóa, từng ký tự mã rồi phím Enter. Mã không được lưu trên thiết bị.',
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              if (showUnencryptedWarning) ...[
                const SizedBox(height: 12),
                Container(
                  key: const Key('screen-unlock-security-warning'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: statusColors.warning.withAlpha(28),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: statusColors.warning.withAlpha(140),
                    ),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.warning_amber_rounded,
                        size: 18,
                        color: statusColors.warning,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          kUnencryptedPinWarningMessage,
                          style: textTheme.bodySmall?.copyWith(
                            color: statusColors.warning,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    'Bàn phím:',
                    style: textTheme.labelMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  ChoiceChip(
                    key: const Key('screen-unlock-mode-number'),
                    label: const Text('Số'),
                    selected: _numericKeyboard,
                    showCheckmark: false,
                    visualDensity: VisualDensity.compact,
                    onSelected: _sending
                        ? null
                        : (_) => setState(() => _numericKeyboard = true),
                  ),
                  ChoiceChip(
                    key: const Key('screen-unlock-mode-text'),
                    label: const Text('Văn bản'),
                    selected: !_numericKeyboard,
                    showCheckmark: false,
                    visualDensity: VisualDensity.compact,
                    onSelected: _sending
                        ? null
                        : (_) => setState(() => _numericKeyboard = false),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    'Đánh thức:',
                    style: textTheme.labelMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  ChoiceChip(
                    key: const Key('screen-unlock-wake-escape'),
                    label: const Text('Escape'),
                    selected: _wakeKey == 'Escape',
                    showCheckmark: false,
                    visualDensity: VisualDensity.compact,
                    onSelected: _sending
                        ? null
                        : (_) => setState(() => _wakeKey = 'Escape'),
                  ),
                  ChoiceChip(
                    key: const Key('screen-unlock-wake-space'),
                    label: const Text('Space'),
                    selected: _wakeKey == 'Space',
                    showCheckmark: false,
                    visualDensity: VisualDensity.compact,
                    onSelected: _sending
                        ? null
                        : (_) => setState(() => _wakeKey = 'Space'),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('screen-unlock-pin-field'),
                controller: _pinController,
                focusNode: _pinFocus,
                enabled: !_sending,
                obscureText: true,
                enableSuggestions: false,
                autocorrect: false,
                enableIMEPersonalizedLearning: false,
                autofillHints: null,
                keyboardType: _numericKeyboard
                    ? TextInputType.number
                    : TextInputType.text,
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => unawaited(_submit()),
                onChanged: (_) {
                  if (_error.isNotEmpty || _sentSuccess) {
                    setState(() {
                      _error = '';
                      _sentSuccess = false;
                    });
                  }
                },
                decoration: InputDecoration(
                  labelText: _numericKeyboard ? 'Mã PIN' : 'Mật khẩu',
                  hintText: _numericKeyboard
                      ? 'Nhập mã PIN mở khóa…'
                      : 'Nhập mật khẩu mở khóa…',
                  prefixIcon: const Icon(Icons.password_rounded, size: 18),
                ),
              ),
              AnimatedSize(
                duration: animDuration,
                curve: Curves.easeOutCubic,
                alignment: Alignment.topCenter,
                child: AnimatedSwitcher(
                  duration: animDuration,
                  child: _error.isNotEmpty
                      ? Container(
                          key: const Key('screen-unlock-error'),
                          margin: const EdgeInsets.only(top: 12),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            color: scheme.errorContainer.withAlpha(85),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: scheme.error.withAlpha(140),
                            ),
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                Icons.error_outline_rounded,
                                size: 18,
                                color: scheme.error,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  _error,
                                  style: textTheme.bodySmall?.copyWith(
                                    color: scheme.error,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        )
                      : _sentSuccess
                      ? Container(
                          key: const Key('screen-unlock-success'),
                          margin: const EdgeInsets.only(top: 12),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            color: statusColors.success.withAlpha(28),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: statusColors.success.withAlpha(140),
                            ),
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                Icons.check_circle_outline_rounded,
                                size: 18,
                                color: statusColors.success,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'Đã gửi mã mở khóa. Nếu màn hình vẫn khóa, hãy kiểm tra lại mã hoặc thử phím đánh thức Space.',
                                  style: textTheme.bodySmall?.copyWith(
                                    color: statusColors.success,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        )
                      : const SizedBox.shrink(
                          key: ValueKey('screen-unlock-status-idle'),
                        ),
                ),
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                key: const Key('screen-unlock-submit-btn'),
                onPressed: _sending ? null : _submit,
                icon: _sending
                    ? const ThrottledSpinner(size: 16, strokeWidth: 2)
                    : const Icon(Icons.lock_open_rounded, size: 18),
                label: AnimatedSwitcher(
                  duration: animDuration,
                  child: Text(
                    _sending ? 'Đang gửi mã…' : 'Mở khóa',
                    key: ValueKey(_sending ? 'busy' : 'idle'),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
