import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/chat/presentation/run_command_dialog.dart';
import 'package:muop_agent/features/ssh/domain/ssh_repository.dart';

/// Lệnh cài luôn chạy trên máy chủ đang kết nối, kể cả trong thẻ cập nhật
/// ứng dụng. Cho người dùng kiểm tra máy đích và lệnh trước khi mở terminal.
class InstallCommandButton extends StatefulWidget {
  const InstallCommandButton({
    super.key,
    required this.serverAddress,
    required this.command,
    required this.onRefresh,
    required this.enabled,
    this.serverLabel,
    this.sshRepository,
  });

  final String serverAddress;
  final String? serverLabel;
  final String command;
  final Future<void> Function() onRefresh;
  final bool enabled;
  final SshRepository? sshRepository;

  @override
  State<InstallCommandButton> createState() => _InstallCommandButtonState();
}

class _InstallCommandButtonState extends State<InstallCommandButton> {
  bool _busy = false;

  Future<void> _run() async {
    if (_busy || !widget.enabled) return;
    final address = widget.serverAddress;
    final target = widget.serverLabel ?? address;
    final command = widget.command;
    setState(() => _busy = true);
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: const Text('Chạy lệnh cài trên máy chủ?'),
          content: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(target, style: Theme.of(ctx).textTheme.titleSmall),
              const SizedBox(height: 8),
              const Text(
                'Lệnh sẽ chạy qua SSH trên máy chủ này. Nếu ứng dụng ở máy khác, hãy tải gói cài đặt để cập nhật ứng dụng.',
              ),
              const SizedBox(height: 12),
              SelectableText(
                command,
                style: const TextStyle(fontFamily: 'monospace'),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Hủy'),
            ),
            FilledButton(
              key: const Key('install-command-confirm'),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Chạy lệnh'),
            ),
          ],
        ),
      );
      if (!mounted || confirmed != true) return;
      bool isCurrentTarget() =>
          mounted &&
          widget.enabled &&
          widget.serverAddress == address &&
          (widget.serverLabel ?? address) == target &&
          widget.command == command;
      if (!isCurrentTarget()) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Thông tin cài đặt đã thay đổi. Vui lòng kiểm tra lại.',
            ),
          ),
        );
        return;
      }
      await showRunCommandDialog(
        context,
        serverAddress: address,
        command: command,
        sshRepository: widget.sshRepository,
        isCurrentTarget: isCurrentTarget,
      );
      if (mounted && widget.serverAddress == address) await widget.onRefresh();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return OutlinedButton.icon(
      onPressed:
          widget.enabled && !_busy && widget.serverAddress.trim().isNotEmpty
          ? _run
          : null,
      icon: _busy
          ? const ThrottledSpinner(size: 14, strokeWidth: 2)
          : const Icon(Icons.terminal_rounded, size: 16),
      label: Text(_busy ? 'Đang mở terminal…' : 'Chạy qua SSH'),
    );
  }
}
