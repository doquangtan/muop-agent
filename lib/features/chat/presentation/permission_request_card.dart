import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';

/// Thẻ hỏi quyền dùng tool của Claude (như extension Claude Code): tool sắp chạy, tóm tắt đầu vào,
/// và hai nút Cho phép / Từ chối.
///
/// Bấm nút là khóa ngay (trạng thái đang gửi). Thẻ chỉ biến mất khi máy chủ xóa yêu cầu khỏi luồng stream,
/// nghĩa là máy chủ đã nhận quyết định. Nếu máy chủ từ chối hoặc không kết nối được thì hiện lỗi và mở lại nút.
class PermissionRequestCard extends StatefulWidget {
  const PermissionRequestCard({
    super.key,
    required this.request,
    required this.onAnswer,
  });

  final PermissionRequest request;

  /// Gửi quyết định (`true` = cho phép). Trả về `null` khi máy chủ nhận, hoặc thông báo lỗi.
  final Future<String?> Function(bool allow) onAnswer;

  @override
  State<PermissionRequestCard> createState() => _PermissionRequestCardState();
}

class _PermissionRequestCardState extends State<PermissionRequestCard> {
  bool _sending = false;
  bool _allowSent = false;
  String _error = '';

  Future<void> _answer(bool allow) async {
    if (_sending) return;
    setState(() {
      _sending = true;
      _allowSent = allow;
      _error = '';
    });
    final error = await widget.onAnswer(allow);
    if (!mounted) return;
    if (error == null) {
      // Đã nhận: giữ trạng thái đang xử lý cho tới khi máy chủ xóa thẻ
      return;
    }
    setState(() {
      _sending = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final warning = context.status.warning;
    final request = widget.request;
    final summary = request.summary;

    return Material(
      key: const Key('permission-request-card'),
      color: scheme.surfaceContainerHighest.withAlpha(220),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: warning.withAlpha(140), width: 0.9),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Icon(Icons.shield_outlined, size: 18, color: warning),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Agent muốn dùng ${request.toolName}',
                        key: const Key('permission-request-title'),
                        style: textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: scheme.onSurface,
                        ),
                      ),
                      if (summary.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          summary,
                          key: const Key('permission-request-summary'),
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                            fontFamily: 'monospace',
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (_sending)
                  Padding(
                    padding: const EdgeInsets.only(right: 10),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ThrottledSpinner(
                          size: 14,
                          strokeWidth: 2,
                          color: scheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          _allowSent ? 'Đang cho phép…' : 'Đang từ chối…',
                          key: const Key('permission-request-busy'),
                          style: textTheme.labelMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                OutlinedButton(
                  key: const Key('permission-request-deny'),
                  onPressed: _sending ? null : () => _answer(false),
                  child: const Text('Từ chối'),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  key: const Key('permission-request-allow'),
                  onPressed: _sending ? null : () => _answer(true),
                  child: const Text('Cho phép'),
                ),
              ],
            ),
            if (_error.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                _error,
                key: const Key('permission-request-error'),
                style: textTheme.labelSmall?.copyWith(
                  color: context.scheme.error,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
