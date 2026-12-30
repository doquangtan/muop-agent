import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/quota/data/quota_overview_repository.dart';
import 'package:muop_agent/features/quota/presentation/quota_overview_view.dart';

/// Chiều rộng cột "Quota các CLI" bên phải trên desktop.
const double kQuotaPanelWidth = 340;

/// Khe bên phải vùng chat trên desktop: mở ra/thu lại bằng animation chiều rộng. Khi đóng hoàn toàn thì
/// không dựng nội dung, nên không gọi máy chủ khi người dùng không mở.
class QuotaOverviewSlot extends StatelessWidget {
  const QuotaOverviewSlot({
    super.key,
    required this.open,
    required this.serverAddress,
    required this.onClose,
    this.repository = const HttpQuotaOverviewRepository(),
    this.refreshKey,
  });

  final bool open;
  final String serverAddress;
  final VoidCallback onClose;
  final QuotaOverviewRepository repository;
  final Object? refreshKey;

  @override
  Widget build(BuildContext context) {
    final duration = reduceMotionOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 240);
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(end: open ? kQuotaPanelWidth : 0),
      duration: duration,
      curve: Curves.easeOutCubic,
      builder: (context, width, _) {
        if (width <= 0 && !open) return const SizedBox.shrink();
        return SizedBox(
          width: width,
          child: ClipRect(
            child: OverflowBox(
              alignment: Alignment.centerLeft,
              minWidth: kQuotaPanelWidth,
              maxWidth: kQuotaPanelWidth,
              child: QuotaOverviewPanel(
                serverAddress: serverAddress,
                repository: repository,
                refreshKey: refreshKey,
                onClose: onClose,
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Cột "Quota các CLI" bên phải trên desktop.
class QuotaOverviewPanel extends StatelessWidget {
  const QuotaOverviewPanel({
    super.key,
    required this.serverAddress,
    required this.onClose,
    this.repository = const HttpQuotaOverviewRepository(),
    this.refreshKey,
  });

  final String serverAddress;
  final VoidCallback onClose;
  final QuotaOverviewRepository repository;
  final Object? refreshKey;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Container(
      key: const Key('quota-overview-panel'),
      width: kQuotaPanelWidth,
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        border: Border(left: BorderSide(color: scheme.outlineVariant)),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: SafeArea(
          child: QuotaOverviewView(
            serverAddress: serverAddress,
            repository: repository,
            refreshKey: refreshKey,
            onClose: onClose,
          ),
        ),
      ),
    );
  }
}
