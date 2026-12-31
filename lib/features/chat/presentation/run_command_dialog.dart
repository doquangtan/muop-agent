import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/ssh/domain/ssh_entities.dart';
import 'package:muop_agent/features/ssh/domain/ssh_repository.dart';
import 'package:muop_agent/features/ssh/presentation/ssh_terminal_panel.dart';

const _shellLanguages = {
  '',
  'bash',
  'sh',
  'shell',
  'zsh',
  'console',
  'terminal',
};

/// Khối mã có thể chạy trong shell: ngôn ngữ là shell (hoặc không ghi) và có nội dung.
bool isRunnableShellBlock(String language, String text) {
  return _shellLanguages.contains(language.trim().toLowerCase()) &&
      text.trim().isNotEmpty;
}

/// Bỏ dấu nhắc `$ ` đầu dòng khi AI viết mẫu lệnh dạng console.
String _cleanCommand(String text) {
  return text
      .split('\n')
      .map((l) => l.startsWith(r'$ ') ? l.substring(2) : l)
      .join('\n')
      .trim();
}

/// Mở terminal của "Máy này" (shell local của server) trong dialog và chạy [command].
/// Người dùng theo dõi đầu ra và nhập mật khẩu sudo qua thanh nhập tại chỗ phía trên terminal.
Future<void> showRunCommandDialog(
  BuildContext context, {
  required String serverAddress,
  required String command,
  String? workingDirectory,
  SshRepository? sshRepository,
  bool Function()? isCurrentTarget,
}) async {
  final ssh = sshRepository ?? AppDependencies.ssh;
  final cmd = _cleanCommand(command);
  // Danh sách máy lấy qua REST nhưng PTY dùng socket dùng chung. Kiểm tra
  // lại trước khi gửi để tránh chạy nhầm máy khi đổi kết nối.
  bool matchesTarget() =>
      serverAddress.trim().isNotEmpty &&
      (isCurrentTarget?.call() ?? true) &&
      (sshRepository != null ||
          (AppDependencies.socket.connected &&
              AppDependencies.socket.connectedBaseUrl ==
                  normalizeBaseUrl(serverAddress)));
  if (cmd.isEmpty || !matchesTarget()) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Hãy kết nối đúng máy chủ trước khi chạy lệnh qua SSH.'),
      ),
    );
    return;
  }
  SshHost? local;
  String? error;
  try {
    final hosts = await ssh.fetchSshHosts(serverAddress);
    for (final h in hosts) {
      if (h.builtin) local = h;
    }
    if (local == null) error = 'Server chưa có máy "Máy này"';
  } catch (_) {
    error = 'Không tải được danh sách máy SSH. Hãy kiểm tra kết nối.';
  }
  if (!context.mounted) return;
  if (!matchesTarget()) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Kết nối máy chủ đã thay đổi. Chưa chạy lệnh.'),
      ),
    );
    return;
  }
  if (local == null) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(error ?? 'Không mở được terminal')));
    return;
  }
  final host = local;
  await showDialog<void>(
    context: context,
    builder: (ctx) {
      final size = MediaQuery.sizeOf(ctx);
      return Dialog(
        insetPadding: const EdgeInsets.all(12),
        backgroundColor: ctx.scheme.surface,
        child: SizedBox(
          width: size.width < 760 ? size.width : 880,
          height: size.height * 0.8,
          child: SshTerminalPanel(
            hostId: host.id,
            hostName: host.name,
            hostAddress: host.address,
            serverAddress: serverAddress,
            workingDirectory: workingDirectory,
            sshRepository: sshRepository,
            initialCommand: cmd,
            canRunInitialCommand: matchesTarget,
            hint: 'Đang chạy lệnh trên máy server. Khi cần mật khẩu sudo, thanh nhập mật khẩu sẽ hiện ngay phía trên terminal.',
            onHide: () => Navigator.of(ctx).pop(),
            onEnded: () => Navigator.of(ctx).pop(),
          ),
        ),
      );
    },
  );
}
