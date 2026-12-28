import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/mermaid/mermaid_diagram_view.dart';

/// Trình hiển thị Markdown thống nhất toàn ứng dụng dùng `flutter_markdown_plus`.
///
/// Hỗ trợ đầy đủ GFM (bảng cuộn ngang, checklist, strikethrough, autolink),
/// GitHub Alerts (`> [!NOTE]`, `> [!TIP]`, `> [!IMPORTANT]`, `> [!WARNING]`, `> [!CAUTION]`),
/// khối Mermaid ([MermaidBlockCard]), khối mã có nút sao chép (và nút chạy lệnh khi truyền
/// [canRunCode]/[onRunCode]), đồng bộ hệ màu Apple / Xcode Dark & Light.
class AppMarkdownView extends StatelessWidget {
  const AppMarkdownView({
    super.key,
    required this.data,
    this.isMobile = false,
    this.fitContent = false,
    this.textColor,
    this.onLinkTap,
    this.canRunCode,
    this.onRunCode,
    this.isRunLocked = false,
  });

  final String data;
  final bool isMobile;

  /// `true` cho bong bóng chat (ôm gọn theo độ rộng nội dung); `false` cho tài liệu dài.
  final bool fitContent;

  /// Màu chữ cơ sở (mặc định dùng `colorScheme.onSurface`).
  final Color? textColor;

  final void Function(String url, String label)? onLinkTap;
  final bool Function(String language, String code)? canRunCode;
  final void Function(String code)? onRunCode;
  final bool isRunLocked;

  static final md.ExtensionSet _extensionSet = md.ExtensionSet(
    List<md.BlockSyntax>.unmodifiable(<md.BlockSyntax>[
      ...md.ExtensionSet.gitHubFlavored.blockSyntaxes,
      const md.AlertBlockSyntax(),
    ]),
    md.ExtensionSet.gitHubFlavored.inlineSyntaxes,
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final status = context.status;
    final baseColor = textColor ?? scheme.onSurface;
    final bodySize = isMobile ? 13.5 : 14.0;

    final baseSheet = MarkdownStyleSheet.fromMaterialUiTheme(theme);
    final styleSheet = baseSheet.copyWith(
      p: TextStyle(
        fontSize: bodySize,
        height: 1.55,
        color: baseColor,
      ),
      pPadding: const EdgeInsets.symmetric(vertical: 2),
      h1: TextStyle(
        fontSize: isMobile ? 18.0 : 20.0,
        fontWeight: FontWeight.w800,
        height: 1.3,
        letterSpacing: -0.3,
        color: baseColor,
      ),
      h1Padding: const EdgeInsets.only(top: 12, bottom: 4),
      h2: TextStyle(
        fontSize: isMobile ? 16.0 : 17.5,
        fontWeight: FontWeight.w700,
        height: 1.32,
        letterSpacing: -0.2,
        color: baseColor,
      ),
      h2Padding: const EdgeInsets.only(top: 10, bottom: 4),
      h3: TextStyle(
        fontSize: isMobile ? 14.8 : 15.5,
        fontWeight: FontWeight.w700,
        height: 1.35,
        color: baseColor,
      ),
      h3Padding: const EdgeInsets.only(top: 8, bottom: 3),
      h4: TextStyle(
        fontSize: isMobile ? 13.8 : 14.5,
        fontWeight: FontWeight.w700,
        height: 1.38,
        color: baseColor,
      ),
      h4Padding: const EdgeInsets.only(top: 6, bottom: 2),
      h5: TextStyle(
        fontSize: bodySize,
        fontWeight: FontWeight.w700,
        color: baseColor,
      ),
      h6: TextStyle(
        fontSize: isMobile ? 13.0 : 13.5,
        fontWeight: FontWeight.w700,
        color: scheme.onSurfaceVariant,
      ),
      strong: TextStyle(
        fontWeight: FontWeight.w700,
        color: baseColor,
      ),
      em: TextStyle(
        fontStyle: FontStyle.italic,
        color: scheme.onSurfaceVariant,
      ),
      del: TextStyle(
        decoration: TextDecoration.lineThrough,
        color: scheme.onSurfaceVariant,
      ),
      a: TextStyle(
        color: scheme.primary,
        fontWeight: FontWeight.w600,
        decoration: TextDecoration.underline,
        decorationColor: scheme.primary.withValues(alpha: 0.75),
      ),
      code: TextStyle(
        fontFamily: 'monospace',
        fontSize: isMobile ? 12.0 : 12.5,
        fontWeight: FontWeight.w600,
        color: status.warning,
        backgroundColor: scheme.surfaceContainerHigh,
      ),
      codeblockPadding: EdgeInsets.zero,
      codeblockDecoration: const BoxDecoration(),
      blockquote: TextStyle(
        fontSize: isMobile ? 13.0 : 13.5,
        fontStyle: FontStyle.italic,
        color: baseColor.withValues(alpha: 0.88),
        height: 1.48,
      ),
      blockquotePadding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      blockquoteDecoration: BoxDecoration(
        color: scheme.primaryContainer.withValues(alpha: 0.16),
        borderRadius: const BorderRadius.horizontal(right: Radius.circular(8)),
        border: Border(
          left: BorderSide(
            color: scheme.primary.withValues(alpha: 0.82),
            width: 3,
          ),
        ),
      ),
      horizontalRuleDecoration: BoxDecoration(
        border: Border(
          top: BorderSide(
            color: scheme.outlineVariant.withValues(alpha: 0.65),
            width: 1,
          ),
        ),
      ),
      listBullet: TextStyle(
        fontSize: bodySize,
        fontWeight: FontWeight.w700,
        color: scheme.primary,
      ),
      listIndent: 20,
      blockSpacing: 8,
      tableHead: TextStyle(
        fontSize: isMobile ? 12.0 : 12.5,
        fontWeight: FontWeight.w700,
        height: 1.4,
        color: baseColor,
      ),
      tableBody: TextStyle(
        fontSize: isMobile ? 12.0 : 12.8,
        height: 1.42,
        color: baseColor,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
      tableBorder: TableBorder.symmetric(
        inside: BorderSide(
          color: scheme.outlineVariant.withValues(alpha: 0.45),
          width: 0.75,
        ),
      ),
      tableColumnWidth: const IntrinsicColumnWidth(),
      tablePadding: EdgeInsets.zero,
      tableHeadCellsPadding: EdgeInsets.symmetric(
        horizontal: isMobile ? 10 : 12,
        vertical: 8,
      ),
      tableCellsPadding: EdgeInsets.symmetric(
        horizontal: isMobile ? 10 : 12,
        vertical: 7,
      ),
      tableHeadCellsDecoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
      ),
      tableCellsDecoration: BoxDecoration(
        color: scheme.surfaceContainerLowest.withValues(alpha: 0.45),
      ),
    );

    return MarkdownBody(
      data: data,
      selectable: false,
      fitContent: fitContent,
      softLineBreak: true,
      extensionSet: _extensionSet,
      styleSheet: styleSheet,
      checkboxBuilder: (checked) => Padding(
        padding: const EdgeInsets.only(right: 4, top: 2),
        child: Icon(
          checked
              ? Icons.check_box_rounded
              : Icons.check_box_outline_blank_rounded,
          size: 16,
          color: checked ? status.success : scheme.onSurfaceVariant,
        ),
      ),
      onTapLink: (text, href, title) {
        final target = (href ?? '').trim().isNotEmpty ? href!.trim() : text;
        onLinkTap?.call(target, text);
      },
      builders: <String, MarkdownElementBuilder>{
        'pre': _CodeBlockElementBuilder(
          isMobile: isMobile,
          canRunCode: canRunCode,
          onRunCode: onRunCode,
          isRunLocked: isRunLocked,
        ),
        'table': _TableContainerBuilder(),
        'div': _GithubAlertDivBuilder(),
      },
    );
  }
}

class _CodeBlockElementBuilder extends MarkdownElementBuilder {
  _CodeBlockElementBuilder({
    required this.isMobile,
    this.canRunCode,
    this.onRunCode,
    this.isRunLocked = false,
  });

  final bool isMobile;
  final bool Function(String language, String code)? canRunCode;
  final void Function(String code)? onRunCode;
  final bool isRunLocked;

  @override
  bool isBlockElement() => true;

  @override
  Widget? visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) {
    var language = '';
    final children = element.children;
    if (children != null) {
      for (final child in children) {
        if (child is md.Element && child.tag == 'code') {
          final cls = child.attributes['class'] ?? '';
          if (cls.startsWith('language-')) {
            language = cls.substring('language-'.length).trim();
          }
          break;
        }
      }
    }

    var code = element.textContent;
    if (code.endsWith('\n')) {
      code = code.substring(0, code.length - 1);
    }

    final langFirst = language.isEmpty
        ? ''
        : language.split(RegExp(r'\s+')).first.toUpperCase();
    if (langFirst == 'MERMAID') {
      return MermaidBlockCard(code: code, isMobile: isMobile);
    }

    final showRun =
        onRunCode != null && (canRunCode?.call(language, code) ?? false);
    return _MarkdownCodeBlockCard(
      language: language,
      code: code,
      showRun: showRun,
      isRunLocked: isRunLocked,
      onRun: showRun ? () => onRunCode!(code) : null,
    );
  }
}

class _MarkdownCodeBlockCard extends StatelessWidget {
  const _MarkdownCodeBlockCard({
    required this.language,
    required this.code,
    required this.showRun,
    required this.isRunLocked,
    this.onRun,
  });

  final String language;
  final String code;
  final bool showRun;
  final bool isRunLocked;
  final VoidCallback? onRun;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final displayLang = language.trim().isNotEmpty ? language.trim() : 'code';

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.85),
          width: 0.85,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerLow,
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(9.2),
              ),
              border: Border(
                bottom: BorderSide(
                  color: scheme.outlineVariant.withValues(alpha: 0.8),
                  width: 0.8,
                ),
              ),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.terminal_rounded,
                  size: 13.5,
                  color: scheme.primary,
                ),
                const SizedBox(width: 6),
                Text(
                  displayLang,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const Spacer(),
                if (showRun && onRun != null) ...[
                  Opacity(
                    opacity: isRunLocked ? 0.45 : 1.0,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(4),
                      onTap: isRunLocked ? null : onRun,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.play_arrow_rounded,
                              size: 14,
                              color: scheme.primary,
                            ),
                            const SizedBox(width: 3),
                            Text(
                              'Run',
                              style: TextStyle(
                                fontSize: 11,
                                color: scheme.primary,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                ],
                InkWell(
                  borderRadius: BorderRadius.circular(4),
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: code));
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                      const SnackBar(
                        content: Text('Đã sao chép đoạn mã'),
                        duration: Duration(seconds: 1),
                      ),
                    );
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.copy_rounded,
                          size: 12.5,
                          color: scheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          'Copy',
                          style: TextStyle(
                            fontSize: 11,
                            color: scheme.onSurfaceVariant,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Text(
                code,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12.5,
                  height: 1.5,
                  color: scheme.onSurface,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TableContainerBuilder extends MarkdownElementBuilder {
  _TableContainerBuilder();

  @override
  bool isBlockElement() => true;

  @override
  Widget? wrapBlockWidget(
    BuildContext context,
    md.Element element,
    Widget child,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        key: const Key('markdown-table-view'),
        margin: const EdgeInsets.symmetric(vertical: 6),
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: scheme.outlineVariant.withValues(alpha: 0.75),
            width: 0.85,
          ),
        ),
        child: child,
      ),
    );
  }
}

class _GithubAlertDivBuilder extends MarkdownElementBuilder {
  _GithubAlertDivBuilder();

  @override
  bool isBlockElement() => true;

  @override
  Widget? wrapBlockWidget(
    BuildContext context,
    md.Element element,
    Widget child,
  ) {
    final cls = element.attributes['class'] ?? '';
    if (!cls.contains('markdown-alert')) return child;

    final scheme = Theme.of(context).colorScheme;
    final status = context.status;
    final (Color accent, IconData icon) = switch (true) {
      _ when cls.contains('markdown-alert-tip') => (
        status.success,
        Icons.lightbulb_outline_rounded,
      ),
      _ when cls.contains('markdown-alert-important') => (
        scheme.tertiary,
        Icons.priority_high_rounded,
      ),
      _ when cls.contains('markdown-alert-warning') => (
        status.warning,
        Icons.warning_amber_rounded,
      ),
      _ when cls.contains('markdown-alert-caution') => (
        scheme.error,
        Icons.report_gmailerrorred_rounded,
      ),
      _ => (scheme.primary, Icons.info_outline_rounded),
    };

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: accent.withValues(alpha: 0.30), width: 0.85),
      ),
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(width: 3.5, color: accent),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 10, 12, 10),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 2, right: 8),
                      child: Icon(icon, size: 16, color: accent),
                    ),
                    Expanded(child: child),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
