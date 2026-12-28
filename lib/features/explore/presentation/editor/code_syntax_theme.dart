import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/explore/presentation/editor/code_language.dart';
import 'package:re_editor/re_editor.dart';

/// Ngưỡng kích thước tệp tối đa để chạy tô cú pháp (512 KB).
const int kCodeHighlightMaxBytes = 512 * 1024;

/// Độ dài tối đa của một dòng được tô cú pháp (10 KB).
const int kCodeHighlightMaxLineLength = 10 * 1024;

/// Bảng màu bề mặt và thành phần giao diện của trình soạn thảo.
///
/// Toàn bộ màu được suy ra từ `context.scheme` và `context.status` (không hardcode màu cố định),
/// đồng bộ cả chế độ Sáng/Tối và chuyển sang bề mặt đục rõ nét khi bật `highContrast`.
@immutable
class CodeEditorPalette {
  const CodeEditorPalette({
    required this.background,
    required this.gutterBackground,
    required this.gutterDivider,
    required this.lineNumber,
    required this.activeLineNumber,
    required this.currentLineHighlight,
    required this.text,
    required this.hintText,
    required this.cursor,
    required this.selection,
    required this.matchHighlight,
    required this.chunkIndicator,
    required this.barBackground,
    required this.barBorder,
    required this.inputFill,
    required this.scrollbarThumb,
    required this.badgeBackground,
    required this.badgeForeground,
    required this.activeToggleBackground,
    required this.activeToggleForeground,
    required this.errorText,
    required this.highContrast,
  });

  final Color background;
  final Color gutterBackground;
  final Color gutterDivider;
  final Color lineNumber;
  final Color activeLineNumber;
  final Color currentLineHighlight;
  final Color text;
  final Color hintText;
  final Color cursor;
  final Color selection;
  final Color matchHighlight;
  final Color chunkIndicator;
  final Color barBackground;
  final Color barBorder;
  final Color inputFill;
  final Color scrollbarThumb;
  final Color badgeBackground;
  final Color badgeForeground;
  final Color activeToggleBackground;
  final Color activeToggleForeground;
  final Color errorText;
  final bool highContrast;

  factory CodeEditorPalette.of(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);

    final background = highContrast
        ? scheme.surface
        : (isDark ? scheme.surfaceContainer : scheme.surface);
    final gutterBackground = highContrast
        ? scheme.surfaceContainerLow
        : scheme.surfaceContainerLow;
    final barBackground = highContrast
        ? scheme.surfaceContainerHigh
        : scheme.surfaceContainerHigh;
    final border = highContrast ? scheme.outline : scheme.outlineVariant;

    return CodeEditorPalette(
      background: background,
      gutterBackground: gutterBackground,
      gutterDivider: border,
      lineNumber: scheme.onSurfaceVariant.withValues(
        alpha: highContrast ? 0.95 : 0.68,
      ),
      activeLineNumber: scheme.onSurface,
      currentLineHighlight: highContrast
          ? scheme.surfaceContainerHigh
          : scheme.onSurface.withValues(alpha: isDark ? 0.055 : 0.045),
      text: scheme.onSurface,
      hintText: scheme.onSurfaceVariant,
      cursor: scheme.primary,
      selection: scheme.primary.withValues(alpha: highContrast ? 0.36 : 0.24),
      matchHighlight: status.warning.withValues(
        alpha: highContrast ? 0.44 : 0.28,
      ),
      chunkIndicator: scheme.onSurfaceVariant.withValues(
        alpha: highContrast ? 0.95 : 0.72,
      ),
      barBackground: barBackground,
      barBorder: border,
      inputFill: highContrast
          ? scheme.surface
          : scheme.surfaceContainerHighest.withValues(
              alpha: isDark ? 0.7 : 0.88,
            ),
      scrollbarThumb: scheme.onSurfaceVariant.withValues(
        alpha: highContrast ? 0.65 : 0.34,
      ),
      badgeBackground: scheme.secondaryContainer,
      badgeForeground: scheme.onSecondaryContainer,
      activeToggleBackground: scheme.primaryContainer,
      activeToggleForeground: scheme.onPrimaryContainer,
      errorText: scheme.error,
      highContrast: highContrast,
    );
  }
}

/// Dựng bảng màu tô cú pháp cho `re_highlight` hoàn toàn từ `ColorScheme` và `AppStatusColors`.
Map<String, TextStyle> buildCodeSyntaxTheme(
  ColorScheme scheme,
  AppStatusColors status, {
  bool highContrast = false,
}) {
  final commentColor = scheme.onSurfaceVariant.withValues(
    alpha: highContrast ? 0.92 : 0.76,
  );
  final keywordStyle = TextStyle(
    color: scheme.tertiary,
    fontWeight: highContrast ? FontWeight.w600 : FontWeight.w500,
  );
  final stringStyle = TextStyle(color: status.success);
  final numberOrTypeStyle = TextStyle(color: status.warning);
  final functionOrTitleStyle = TextStyle(color: scheme.primary);
  final variableOrAttrStyle = TextStyle(color: scheme.secondary);
  final tagOrDeleteStyle = TextStyle(color: scheme.error);
  final commentStyle = TextStyle(
    color: commentColor,
    fontStyle: FontStyle.italic,
  );

  return {
    'root': TextStyle(color: scheme.onSurface),
    'comment': commentStyle,
    'quote': commentStyle,
    'doctag': keywordStyle,
    'keyword': keywordStyle,
    'formula': keywordStyle,
    'selector-tag': keywordStyle,
    'string': stringStyle,
    'regexp': stringStyle,
    'addition': stringStyle,
    'meta-string': stringStyle,
    'code': stringStyle,
    'number': numberOrTypeStyle,
    'literal': numberOrTypeStyle,
    'type': numberOrTypeStyle,
    'built_in': numberOrTypeStyle,
    'title.class_': numberOrTypeStyle,
    'class-title': numberOrTypeStyle,
    'title': functionOrTitleStyle,
    'title.function_': functionOrTitleStyle,
    'function': functionOrTitleStyle,
    'symbol': functionOrTitleStyle,
    'bullet': functionOrTitleStyle,
    'link': functionOrTitleStyle,
    'meta': functionOrTitleStyle,
    'selector-id': functionOrTitleStyle,
    'section': functionOrTitleStyle,
    'attr': variableOrAttrStyle,
    'attribute': variableOrAttrStyle,
    'variable': variableOrAttrStyle,
    'template-variable': variableOrAttrStyle,
    'params': variableOrAttrStyle,
    'selector-class': variableOrAttrStyle,
    'selector-attr': variableOrAttrStyle,
    'selector-pseudo': variableOrAttrStyle,
    'name': tagOrDeleteStyle,
    'tag': tagOrDeleteStyle,
    'deletion': tagOrDeleteStyle,
    'subst': tagOrDeleteStyle,
    'emphasis': const TextStyle(fontStyle: FontStyle.italic),
    'strong': const TextStyle(fontWeight: FontWeight.bold),
  };
}

/// Dựng [CodeHighlightTheme] cho `CodeEditor` ứng với [language] hiện tại.
///
/// Trả về `null` với văn bản thường hoặc khi tắt tô màu (ví dụ tệp rất lớn) để tránh
/// chạy isolate không cần thiết.
CodeHighlightTheme? buildCodeHighlightTheme({
  required BuildContext context,
  required CodeLanguageSpec language,
  int maxSize = kCodeHighlightMaxBytes,
  int maxLineLength = kCodeHighlightMaxLineLength,
}) {
  final mode = language.highlightMode;
  if (mode == null) return null;

  final highContrast = MediaQuery.highContrastOf(context);
  return CodeHighlightTheme(
    languages: {
      language.id: CodeHighlightThemeMode(
        mode: mode,
        maxSize: maxSize,
        maxLineLength: maxLineLength,
      ),
    },
    theme: buildCodeSyntaxTheme(
      context.scheme,
      context.status,
      highContrast: highContrast,
    ),
  );
}
