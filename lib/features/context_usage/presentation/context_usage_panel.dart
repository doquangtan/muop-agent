import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/context_usage/data/context_usage_repository.dart';
import 'package:muop_agent/features/context_usage/presentation/context_usage_view.dart';

/// Chiều rộng cột "Cửa sổ ngữ cảnh" bên phải trên desktop
const double kContextPanelWidth = 340;

/// Khe bên phải vùng chat trên desktop: mở ra/thu lại bằng animation chiều rộng. Khi đóng hoàn toàn thì
/// không dựng nội dung, nên không gọi máy chủ khi người dùng không mở.
class ContextUsageSlot extends StatelessWidget {
  const ContextUsageSlot({
    super.key,
    required this.open,
    required this.serverAddress,
    required this.conversationId,
    required this.onClose,
    this.repository = const HttpContextUsageRepository(),
    this.refreshKey,
    this.unavailableReason,
  });

  final bool open;
  final String serverAddress;
  final String? conversationId;
  final VoidCallback onClose;
  final ContextUsageRepository repository;
  final Object? refreshKey;
  final String? unavailableReason;

  @override
  Widget build(BuildContext context) {
    final duration = reduceMotionOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 240);
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(end: open ? kContextPanelWidth : 0),
      duration: duration,
      curve: Curves.easeOutCubic,
      builder: (context, width, _) {
        if (width <= 0 && !open) return const SizedBox.shrink();
        return SizedBox(
          width: width,
          child: ClipRect(
            child: OverflowBox(
              alignment: Alignment.centerLeft,
              minWidth: kContextPanelWidth,
              maxWidth: kContextPanelWidth,
              child: ContextUsagePanel(
                serverAddress: serverAddress,
                conversationId: conversationId,
                repository: repository,
                refreshKey: refreshKey,
                unavailableReason: unavailableReason,
                onClose: onClose,
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Cột "Cửa sổ ngữ cảnh" (giống sidebar, nằm bên phải)
class ContextUsagePanel extends StatelessWidget {
  const ContextUsagePanel({
    super.key,
    required this.serverAddress,
    required this.conversationId,
    required this.onClose,
    this.repository = const HttpContextUsageRepository(),
    this.refreshKey,
    this.unavailableReason,
  });

  final String serverAddress;
  final String? conversationId;
  final VoidCallback onClose;
  final ContextUsageRepository repository;
  final Object? refreshKey;
  final String? unavailableReason;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Container(
      key: const Key('context-usage-panel'),
      width: kContextPanelWidth,
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        border: Border(left: BorderSide(color: scheme.outlineVariant)),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: SafeArea(
          child: ContextUsageView(
            serverAddress: serverAddress,
            conversationId: conversationId,
            repository: repository,
            refreshKey: refreshKey,
            unavailableReason: unavailableReason,
            onClose: onClose,
          ),
        ),
      ),
    );
  }
}
