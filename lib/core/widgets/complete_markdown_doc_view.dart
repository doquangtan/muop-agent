import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/widgets/app_markdown_view.dart';

/// Trình hiển thị tài liệu Markdown hoàn chỉnh dùng `flutter_markdown_plus`
/// (thông qua [AppMarkdownView] bọc trong [SelectionArea]).
class CompleteMarkdownDocView extends StatelessWidget {
  const CompleteMarkdownDocView({
    super.key,
    required this.markdown,
    this.isMobile = false,
    this.onLinkTap,
  });

  final String markdown;
  final bool isMobile;
  final void Function(String url, String label)? onLinkTap;

  @override
  Widget build(BuildContext context) {
    return SelectionArea(
      child: AppMarkdownView(
        data: markdown,
        isMobile: isMobile,
        fitContent: false,
        onLinkTap: onLinkTap,
      ),
    );
  }
}
