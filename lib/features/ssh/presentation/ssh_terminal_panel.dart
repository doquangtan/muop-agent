import 'dart:async';
import 'dart:convert';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/widgets/throttled_linear_progress.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:xterm/xterm.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/ssh/domain/ssh_entities.dart';
import 'package:muop_agent/features/ssh/domain/ssh_repository.dart';

/// Terminal SSH tương tác dùng chung: đầu ra từ server được render bằng xterm, phím gõ gửi về PTY trên server.
/// Dùng làm màn hình đầy đủ (`SshTerminalScreen`) hoặc khung nhỏ nhúng trong màn khác (wizard đồng ý điều khoản).
///
/// - Thoát khung chỉ tách khỏi phiên: phiên vẫn chạy trên server và gắn lại được bằng `sessionId`.
/// - Chỉ nút "Kết thúc" đóng phiên. Ctrl+C được gửi vào tiến trình trong terminal (không đóng khung).
class SshTerminalPanel extends StatefulWidget {
  const SshTerminalPanel({
    super.key,
    required this.hostId,
    required this.hostName,
    required this.hostAddress,
    this.sessionId,
    this.workingDirectory,
    this.serverAddress,
    this.sshRepository,
    this.height,
    this.hint,
    this.onHide,
    this.onEnded,
    this.onClosed,
    this.onRestart,
    this.initialCommand,
    this.canRunInitialCommand,
  });

  final int hostId;
  final String hostName;
  final String hostAddress;

  /// Phiên đang chạy trên server cần gắn lại. Null = mở phiên shell mới.
  final String? sessionId;

  /// Thư mục làm việc khởi tạo khi mở phiên mới (null = thư mục mặc định của shell).
  final String? workingDirectory;

  /// Địa chỉ máy chủ REST để đối soát trạng thái phiên sau khi gửi mật khẩu.
  final String? serverAddress;

  /// Cho phép tiêm repository giả trong widget test; mặc định dùng [AppDependencies.ssh].
  final SshRepository? sshRepository;

  /// Chiều cao cố định (khung nhúng). Null = lấp đầy chỗ của widget cha.
  final double? height;

  /// Ghi chú hiển thị phía trên terminal (ví dụ hướng dẫn đồng ý điều khoản)
  final String? hint;

  /// Ẩn khung nhưng không đóng phiên
  final VoidCallback? onHide;

  /// Người dùng bấm "Kết thúc" (phiên đã đóng)
  final VoidCallback? onEnded;

  /// Phiên đóng từ phía server (tiến trình trong terminal đã thoát)
  final VoidCallback? onClosed;

  /// Bấm "Mở lại" khi phiên đã đóng. Null = mở phiên shell mới trên máy.
  final VoidCallback? onRestart;

  /// Lệnh gõ vào shell ngay khi mở phiên mới (không áp dụng khi gắn lại phiên đang chạy)
  final String? initialCommand;

  /// Kiểm tra lại đích khi socket trả về mã phiên, trước khi gửi lệnh.
  final bool Function()? canRunInitialCommand;

  @override
  State<SshTerminalPanel> createState() => _SshTerminalPanelState();
}

class _SshTerminalPanelState extends State<SshTerminalPanel> {
  final Terminal _terminal = Terminal(maxLines: 5000);
  final List<int> _utf8Pending = [];
  final TextEditingController _passwordController = TextEditingController();

  StreamSubscription<SshTerminalData>? _dataSub;
  StreamSubscription<SshTerminalClosed>? _closedSub;
  StreamSubscription<SshPasswordRequest>? _passwordSub;

  SshRepository get _ssh => widget.sshRepository ?? AppDependencies.ssh;

  String? _sessionId;
  String? _cwd;

  /// Phiên đang chờ mật khẩu (hiển thị thanh nhập mật khẩu tại chỗ phía trên terminal)
  bool _passwordPending = false;
  bool _submittingPassword = false;
  bool _savePassword = false;
  bool _obscurePassword = true;
  String? _passwordHint;

  /// Loại mật khẩu đang hỏi: `ssh` hoặc `sudo`
  String _passwordKind = 'ssh';

  /// Đếm sự kiện `ssh:password:request` để tránh ghi đè sự kiện mới hơn khi không đối soát được GET
  int _passwordEventVersion = 0;

  /// Phiên sẽ gắn vào ở lần mở tiếp theo (null = mở phiên mới)
  String? _attachId;

  /// Sự kiện nhận được trước khi biết sessionId (ack `ssh:open` về chậm hơn đầu ra)
  final List<Object> _early = [];
  bool _opening = true;
  bool _closed = false;
  String? _error;
  int _cols = 100;
  int _rows = 30;

  @override
  void initState() {
    super.initState();
    _attachId = widget.sessionId;
    final initialCwd = widget.workingDirectory?.trim();
    if (_attachId == null && initialCwd != null && initialCwd.isNotEmpty) {
      _cwd = initialCwd;
    }
    _dataSub = _ssh.sshDataStream.listen(_onData);
    _closedSub = _ssh.sshClosedStream.listen(_onClosed);
    _passwordSub = _ssh.sshPasswordRequestStream.listen(_onPasswordRequest);
    _terminal.onOutput = (text) {
      final sid = _sessionId;
      if (sid != null && !_closed) {
        _ssh.sendSshInput(sid, utf8.encode(text));
      }
    };
    _terminal.onResize = (w, h, pixelWidth, pixelHeight) {
      _cols = w;
      _rows = h;
      final sid = _sessionId;
      if (sid != null && !_closed) {
        _ssh.resizeSshTerminal(sid, w, h);
      }
    };
    _open();
  }

  @override
  void dispose() {
    _dataSub?.cancel();
    _closedSub?.cancel();
    _passwordSub?.cancel();
    _passwordController.dispose();
    super.dispose();
  }

  void _onPasswordRequest(SshPasswordRequest req) {
    if (!mounted) return;
    final sid = _sessionId;
    if (sid == null) {
      _early.add(req);
      return;
    }
    if (req.sessionId == sid) {
      _applyPasswordRequest(
        awaiting: req.awaiting,
        wrong: req.wrong,
        kind: req.kind,
      );
    }
  }

  void _applyPasswordRequest({
    required bool awaiting,
    required bool wrong,
    String kind = 'ssh',
  }) {
    if (!mounted || _closed) return;
    _passwordEventVersion++;
    if (!awaiting) {
      _passwordController.clear();
      setState(() {
        _passwordPending = false;
        _submittingPassword = false;
        _passwordHint = null;
      });
      return;
    }
    setState(() {
      _passwordPending = true;
      _passwordKind = kind;
      _submittingPassword = false;
      _passwordHint = wrong ? 'Mật khẩu không đúng, vui lòng nhập lại.' : null;
    });
  }

  void _cancelInlinePassword() {
    if (_submittingPassword) return;
    final sid = _sessionId;
    if (sid != null && !_closed) {
      _ssh.sendSshInput(sid, const [0x03]);
    }
    _passwordController.clear();
    setState(() {
      _passwordPending = false;
      _passwordHint = null;
    });
  }

  Future<void> _submitInlinePassword() async {
    final sid = _sessionId;
    final pw = _passwordController.text;
    if (sid == null || _closed || _submittingPassword || pw.isEmpty) return;

    final eventVersionBefore = _passwordEventVersion;
    setState(() {
      _submittingPassword = true;
      _passwordHint = null;
    });

    String? err;
    try {
      err = await _ssh.sendSshPassword(
        sid,
        password: pw,
        save: _savePassword,
      );
    } catch (e) {
      err = 'Không gửi được mật khẩu: $e';
    }
    if (!mounted || _closed) return;

    SshTerminalSession? reconciled;
    final serverAddr = (widget.serverAddress ?? '').trim();
    if (serverAddr.isNotEmpty) {
      try {
        final sessions = await _ssh.listSshTerminalSessions(serverAddr);
        for (final s in sessions) {
          if (s.sessionId == sid) {
            reconciled = s;
            break;
          }
        }
      } catch (_) {
        // Lỗi mạng khi đối soát GET: không làm kẹt trạng thái bận
      }
    }
    if (!mounted || _closed) return;

    if (err != null) {
      final serverNoLongerAwaiting =
          reconciled != null && !reconciled.awaitingPassword;
      if (serverNoLongerAwaiting) {
        _passwordController.clear();
      }
      setState(() {
        _submittingPassword = false;
        if (serverNoLongerAwaiting) {
          _passwordPending = false;
          _passwordHint = null;
        } else {
          _passwordHint = err;
          if (reconciled != null) {
            _passwordKind = reconciled.passwordKind;
          }
        }
      });
      return;
    }

    _passwordController.clear();
    if (reconciled != null) {
      setState(() {
        _submittingPassword = false;
        _passwordPending = reconciled!.awaitingPassword;
        _passwordKind = reconciled.passwordKind;
        _passwordHint =
            (reconciled.awaitingPassword && reconciled.passwordWrong)
            ? 'Mật khẩu không đúng, vui lòng nhập lại.'
            : null;
      });
      return;
    }

    // Không có serverAddress hoặc đối soát GET không tìm thấy/lỗi mạng:
    // chỉ thu gọn nếu trong lúc chờ không có sự kiện socket mới hơn đã cập nhật trạng thái.
    if (_passwordEventVersion != eventVersionBefore) {
      setState(() => _submittingPassword = false);
      return;
    }
    setState(() {
      _submittingPassword = false;
      _passwordPending = false;
      _passwordHint = null;
    });
  }

  Future<void> _endSession() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Kết thúc phiên SSH?'),
        content: const Text('Tiến trình đang chạy trên máy sẽ bị ngắt.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Hủy'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Kết thúc'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final sid = _sessionId;
    if (sid != null) _ssh.closeSshTerminal(sid);
    widget.onEnded?.call();
  }

  void _restart() {
    if (widget.onRestart != null) {
      widget.onRestart!();
      return;
    }
    _attachId = null;
    _open();
  }

  Future<void> _open() async {
    final trimmedWorkDir = widget.workingDirectory?.trim();
    final fallbackCwd =
        (trimmedWorkDir != null && trimmedWorkDir.isNotEmpty)
        ? trimmedWorkDir
        : null;
    _passwordController.clear();
    setState(() {
      _opening = true;
      _closed = false;
      _error = null;
      _sessionId = null;
      _cwd = _attachId == null ? fallbackCwd : null;
      _passwordPending = false;
      _submittingPassword = false;
      _savePassword = false;
      _obscurePassword = true;
      _passwordHint = null;
      _early.clear();
      _utf8Pending.clear();
    });
    final attachId = _attachId;
    final String sid;
    var resolvedCwd = fallbackCwd;
    var attachAwaiting = false;
    var attachWrong = false;
    var attachKind = 'ssh';
    if (attachId != null) {
      final att = await _ssh.attachSshTerminal(attachId);
      if (!mounted) return;
      if (!att.ok) {
        setState(() {
          _opening = false;
          _closed = true;
          _error = att.error.isEmpty ? 'Phiên đã kết thúc' : att.error;
        });
        return;
      }
      // Vẽ lại màn hình từ đầu ra đã đệm trên server
      _writeBytes(att.buffer);
      sid = att.sessionId;
      final attCwd = att.cwd.trim();
      resolvedCwd = attCwd.isNotEmpty ? attCwd : null;
      attachAwaiting = att.awaitingPassword;
      attachWrong = att.passwordWrong;
      attachKind = att.passwordKind;
    } else {
      final res = await _ssh.openSshTerminal(
        widget.hostId,
        cols: _cols,
        rows: _rows,
        cwd: widget.workingDirectory,
      );
      if (!mounted) return;
      if (!res.ok) {
        setState(() {
          _opening = false;
          _closed = true;
          _error = res.error.isEmpty ? 'Không mở được phiên SSH' : res.error;
        });
        return;
      }
      sid = res.sessionId;
      final cmd = widget.initialCommand;
      if (cmd != null && cmd.trim().isNotEmpty) {
        if (widget.canRunInitialCommand?.call() == false) {
          _ssh.closeSshTerminal(sid);
          setState(() {
            _opening = false;
            _closed = true;
            _error = 'Kết nối máy chủ đã thay đổi. Chưa chạy lệnh.';
          });
          return;
        }
        // PTY đệm đầu vào nên gửi sớm vẫn được shell đọc khi sẵn sàng
        _ssh.sendSshInput(sid, utf8.encode('${cmd.trimRight()}\r'));
      }
    }
    setState(() {
      _sessionId = sid;
      _cwd = resolvedCwd;
      _opening = false;
    });
    // Đồng bộ kích thước hiện tại và xử lý các sự kiện đã đệm
    _ssh.resizeSshTerminal(sid, _cols, _rows);
    // Phiên đã đang chờ mật khẩu từ trước (app thoát rồi mở lại)
    if (attachAwaiting) {
      _applyPasswordRequest(
        awaiting: true,
        wrong: attachWrong,
        kind: attachKind,
      );
    }
    for (final ev in _early) {
      if (ev is SshTerminalData && ev.sessionId == sid) {
        _writeBytes(ev.bytes);
      } else if (ev is SshTerminalClosed && ev.sessionId == sid) {
        _onClosed(ev);
      } else if (ev is SshPasswordRequest && ev.sessionId == sid) {
        _applyPasswordRequest(
          awaiting: ev.awaiting,
          wrong: ev.wrong,
          kind: ev.kind,
        );
      }
    }
    _early.clear();
  }

  void _onData(SshTerminalData data) {
    if (!mounted) return;
    final sid = _sessionId;
    if (sid == null) {
      _early.add(data);
      return;
    }
    if (data.sessionId == sid) _writeBytes(data.bytes);
  }

  void _onClosed(SshTerminalClosed ev) {
    if (!mounted) return;
    final sid = _sessionId;
    if (sid == null) {
      _early.add(ev);
      return;
    }
    if (ev.sessionId != sid || _closed) return;
    _passwordController.clear();
    setState(() {
      _closed = true;
      _passwordPending = false;
      _submittingPassword = false;
      _passwordHint = null;
    });
    final code = ev.exitCode;
    _terminal.write(
      '\r\n\x1b[2m[phiên SSH đã kết thúc${code != null ? ', mã thoát $code' : ''}]\x1b[0m\r\n',
    );
    widget.onClosed?.call();
  }

  /// Ghi byte vào terminal, giữ lại các byte UTF-8 chưa đủ ký tự để ghép với chunk sau
  void _writeBytes(List<int> bytes) {
    _utf8Pending.addAll(bytes);
    final cut = _completeUtf8Length(_utf8Pending);
    if (cut == 0) return;
    final text = utf8.decode(_utf8Pending.sublist(0, cut), allowMalformed: true);
    _utf8Pending.removeRange(0, cut);
    _terminal.write(text);
  }

  /// Độ dài phần đầu của danh sách byte đã đủ ký tự UTF-8 (cắt trước ký tự đang dở)
  static int _completeUtf8Length(List<int> bytes) {
    var i = bytes.length - 1;
    var back = 0;
    while (i >= 0 && back < 4) {
      final b = bytes[i];
      if (b & 0xC0 != 0x80) {
        // b là byte đầu của một ký tự
        final need = b >= 0xF0
            ? 4
            : b >= 0xE0
                ? 3
                : b >= 0xC0
                    ? 2
                    : 1;
        return (bytes.length - i) >= need ? bytes.length : i;
      }
      i--;
      back++;
    }
    return bytes.length;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final hint = widget.hint;
    final reduceMotion = reduceMotionOf(context);
    final animDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 180);
    final showPasswordBar = _passwordPending && !_closed;
    final passwordBarSwitcher = AnimatedSwitcher(
      duration: animDuration,
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      child: showPasswordBar
          ? _inlinePasswordBar(scheme, textTheme)
          : const SizedBox.shrink(key: ValueKey('password-bar-empty')),
    );

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          color: scheme.surface,
          padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      widget.hostName,
                      style: textTheme.labelLarge,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (_cwd != null && _cwd!.isNotEmpty)
                      Text(
                        _cwd!,
                        key: const Key('terminal-cwd-label'),
                        style: textTheme.bodySmall?.copyWith(
                          fontFamily: 'monospace',
                          color: scheme.onSurfaceVariant,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                  ],
                ),
              ),
              if (_closed && !_opening)
                TextButton.icon(
                  onPressed: _restart,
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: const Text('Mở lại'),
                ),
              if (!_closed && _sessionId != null)
                IconButton(
                  tooltip: 'Kết thúc phiên',
                  icon: Icon(Icons.power_settings_new_rounded, color: scheme.error),
                  onPressed: _endSession,
                ),
              if (widget.onHide != null)
                IconButton(
                  tooltip: 'Thu gọn (phiên vẫn chạy)',
                  icon: const Icon(Icons.expand_more_rounded),
                  onPressed: widget.onHide,
                ),
            ],
          ),
        ),
        if (hint != null)
          Container(
            width: double.infinity,
            color: scheme.surfaceContainerHighest,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Text(
              hint,
              style: textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
        if (_opening) const ThrottledLinearProgress(minHeight: 2),
        if (_error != null)
          Container(
            width: double.infinity,
            color: scheme.errorContainer,
            padding: const EdgeInsets.all(10),
            child: Text(
              _error!,
              style: textTheme.bodySmall?.copyWith(color: scheme.onErrorContainer),
            ),
          ),
        if (reduceMotion)
          passwordBarSwitcher
        else
          AnimatedSize(
            duration: animDuration,
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: passwordBarSwitcher,
          ),
        Expanded(child: _terminalView()),
        _keyBar(scheme),
      ],
    );

    final framed = widget.height == null
        ? content
        : SizedBox(height: widget.height, child: content);
    return ClipRRect(
      borderRadius: BorderRadius.circular(widget.height == null ? 0 : 10),
      child: ColoredBox(color: TerminalThemes.defaultTheme.background, child: framed),
    );
  }

  /// Thanh nhập mật khẩu tại chỗ ngay phía trên vùng terminal (không tự bật hộp thoại đè lên)
  Widget _inlinePasswordBar(ColorScheme scheme, TextTheme textTheme) {
    final hint = _passwordHint;
    final canSubmit = !_submittingPassword && _passwordController.text.isNotEmpty;
    final title = _passwordKind == 'sudo'
        ? 'Lệnh sudo đang chờ mật khẩu'
        : 'Máy đang chờ mật khẩu SSH';
    final saveLabel = _passwordKind == 'sudo'
        ? 'Lưu mật khẩu cho máy này (dùng cho sudo)'
        : 'Lưu mật khẩu cho máy này';

    return Container(
      key: const Key('terminal-inline-password-bar'),
      width: double.infinity,
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        border: Border(
          top: BorderSide(color: scheme.outlineVariant, width: 0.8),
          bottom: BorderSide(color: scheme.outlineVariant, width: 0.8),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(Icons.lock_outline_rounded, size: 16, color: scheme.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  title,
                  style: textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          if (hint != null && hint.trim().isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              hint,
              style: textTheme.bodySmall?.copyWith(color: scheme.error),
            ),
          ],
          const SizedBox(height: 8),
          TextField(
            key: const Key('terminal-password-input'),
            controller: _passwordController,
            obscureText: _obscurePassword,
            enabled: !_submittingPassword,
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _submitInlinePassword(),
            decoration: InputDecoration(
              isDense: true,
              hintText: 'Nhập mật khẩu',
              suffixIcon: IconButton(
                tooltip: _obscurePassword ? 'Hiện mật khẩu' : 'Ẩn mật khẩu',
                icon: Icon(
                  _obscurePassword
                      ? Icons.visibility_rounded
                      : Icons.visibility_off_rounded,
                  size: 18,
                ),
                onPressed: _submittingPassword
                    ? null
                    : () => setState(() => _obscurePassword = !_obscurePassword),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Checkbox(
                key: const Key('terminal-password-save'),
                value: _savePassword,
                visualDensity: VisualDensity.compact,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                onChanged: _submittingPassword
                    ? null
                    : (v) => setState(() => _savePassword = v ?? false),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: GestureDetector(
                  onTap: _submittingPassword
                      ? null
                      : () => setState(() => _savePassword = !_savePassword),
                  child: Text(
                    saveLabel,
                    style: textTheme.bodySmall?.copyWith(
                      color: _submittingPassword
                          ? scheme.onSurface.withValues(alpha: 0.45)
                          : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                key: const Key('terminal-password-cancel'),
                onPressed: _submittingPassword ? null : _cancelInlinePassword,
                child: const Text('Hủy'),
              ),
              const SizedBox(width: 8),
              FilledButton(
                key: const Key('terminal-password-submit'),
                onPressed: canSubmit ? _submitInlinePassword : null,
                child: _submittingPassword
                    ? const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ThrottledSpinner(size: 14, strokeWidth: 2),
                          SizedBox(width: 8),
                          Text('Đang gửi…'),
                        ],
                      )
                    : const Text('Xác nhận'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _terminalView() => TerminalView(
        _terminal,
        autofocus: true,
        theme: TerminalThemes.defaultTheme,
      );

  /// Phím điều hướng và phím điều khiển không có trên bàn phím điện thoại (mũi tên, Esc, Tab, Ctrl+C).
  /// Gửi qua `keyInput` của terminal nên đi tới server đúng như phím thật.
  static const _keyBarItems = <(String, TerminalKey, bool)>[
    ('Esc', TerminalKey.escape, false),
    ('Tab', TerminalKey.tab, false),
    ('Ctrl+C', TerminalKey.keyC, true),
    ('↑', TerminalKey.arrowUp, false),
    ('↓', TerminalKey.arrowDown, false),
    ('←', TerminalKey.arrowLeft, false),
    ('→', TerminalKey.arrowRight, false),
    ('Enter', TerminalKey.enter, false),
  ];

  Widget _keyBar(ColorScheme scheme) {
    final enabled = _sessionId != null && !_closed;
    return Container(
      color: scheme.surfaceContainerHigh,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (final (label, key, ctrl) in _keyBarItems)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 3),
                // Không nhận focus: bấm phím không làm mất bàn phím ảo đang mở
                child: Focus(
                  canRequestFocus: false,
                  child: OutlinedButton(
                    onPressed: enabled ? () => _terminal.keyInput(key, ctrl: ctrl) : null,
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(44, 36),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    child: Text(label, style: const TextStyle(fontFamily: 'monospace')),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
