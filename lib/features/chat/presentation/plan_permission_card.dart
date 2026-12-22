import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/interactions/presentation/interaction_dialogs.dart';

/// Thẻ duyệt kế hoạch của Claude (`ExitPlanMode`), như extension Claude Code: tiêu đề, đoạn đầu kế hoạch
/// và nút "Xem & duyệt" mở hộp thoại có Duyệt / Góp ý / Hủy.
///
/// Bấm quyết định là khóa ngay (trạng thái đang gửi). Thẻ chỉ biến mất khi máy chủ xóa yêu cầu khỏi luồng
/// stream, nghĩa là máy chủ đã nhận quyết định. Nếu máy chủ từ chối hoặc không kết nối được thì hiện lỗi
/// trong hộp thoại và mở lại nút.
class PlanPermissionCard extends StatefulWidget {
  const PlanPermissionCard({
    super.key,
    required this.request,
    required this.onDecision,
  });

  final PermissionRequest request;

  /// Gửi quyết định. Trả về `null` khi máy chủ nhận, hoặc thông báo lỗi.
  final Future<String?> Function(PlanDecision decision, String feedback)
  onDecision;

  @override
  State<PlanPermissionCard> createState() => _PlanPermissionCardState();
}

class _PlanPermissionCardState extends State<PlanPermissionCard> {
  bool _sending = false;
  String _error = '';

  Future<String?> _decide(PlanDecision decision, String feedback) async {
    if (_sending) return 'Đang gửi quyết định, vui lòng đợi.';
    setState(() {
      _sending = true;
      _error = '';
    });
    final error = await widget.onDecision(decision, feedback);
    if (!mounted) return error;
    if (error != null) {
      setState(() {
        _sending = false;
        _error = error;
      });
    }
    return error;
  }

  /// Vài dòng đầu của kế hoạch (bỏ dòng trống), để người dùng nhận ra nội dung mà không mở hộp thoại
  String get _preview {
    final lines = widget.request.planMarkdown
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .take(3)
        .toList();
    return lines.join('\n');
  }

  void _openReview() {
    showPlanReviewDialog(
      context: context,
      title: 'Kế hoạch của Claude',
      subtitle: 'Chờ bạn duyệt',
      markdown: widget.request.planMarkdown,
      onDecision: _decide,
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final preview = _preview;

    return Material(
      key: const Key('plan-permission-card'),
      color: scheme.surfaceContainerHighest.withAlpha(220),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: scheme.primary.withAlpha(140), width: 0.9),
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
                  child: Icon(
                    Icons.assignment_outlined,
                    size: 18,
                    color: scheme.primary,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Agent đã trình kế hoạch, chờ bạn duyệt',
                        key: const Key('plan-permission-title'),
                        style: textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: scheme.onSurface,
                        ),
                      ),
                      if (preview.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          preview,
                          key: const Key('plan-permission-preview'),
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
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
                          'Đang gửi quyết định…',
                          key: const Key('plan-permission-busy'),
                          style: textTheme.labelMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                FilledButton(
                  key: const Key('plan-permission-review'),
                  onPressed: _sending ? null : _openReview,
                  child: const Text('Xem & duyệt'),
                ),
              ],
            ),
            if (_error.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                _error,
                key: const Key('plan-permission-error'),
                style: textTheme.labelSmall?.copyWith(color: scheme.error),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
