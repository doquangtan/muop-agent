import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/features/context_usage/data/context_usage_repository.dart';
import 'package:muop_agent/features/context_usage/presentation/context_usage_view.dart';

/// Màn hình riêng "Cửa sổ ngữ cảnh" cho mobile (đẩy lên bằng Navigator).
class ContextUsageScreen extends StatelessWidget {
  const ContextUsageScreen({
    super.key,
    required this.serverAddress,
    required this.conversationId,
    this.repository = const HttpContextUsageRepository(),
    this.unavailableReason,
  });

  final String serverAddress;
  final String? conversationId;
  final ContextUsageRepository repository;
  final String? unavailableReason;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Cửa sổ ngữ cảnh')),
      body: SafeArea(
        child: ContextUsageView(
          serverAddress: serverAddress,
          conversationId: conversationId,
          repository: repository,
          unavailableReason: unavailableReason,
          showHeading: false,
        ),
      ),
    );
  }
}
