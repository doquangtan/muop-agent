import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/features/quota/data/quota_overview_repository.dart';
import 'package:muop_agent/features/quota/presentation/quota_overview_view.dart';

/// Màn hình riêng "Quota các CLI" cho mobile (đẩy lên bằng Navigator).
class QuotaOverviewScreen extends StatelessWidget {
  const QuotaOverviewScreen({
    super.key,
    required this.serverAddress,
    this.repository = const HttpQuotaOverviewRepository(),
    this.refreshKey,
  });

  final String serverAddress;
  final QuotaOverviewRepository repository;
  final Object? refreshKey;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Quota các CLI')),
      body: SafeArea(
        child: QuotaOverviewView(
          serverAddress: serverAddress,
          repository: repository,
          refreshKey: refreshKey,
          showHeading: false,
        ),
      ),
    );
  }
}
