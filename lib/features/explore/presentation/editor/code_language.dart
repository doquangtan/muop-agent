import 'package:re_editor/re_editor.dart';
import 'package:re_highlight/languages/bash.dart';
import 'package:re_highlight/languages/c.dart';
import 'package:re_highlight/languages/cpp.dart';
import 'package:re_highlight/languages/css.dart';
import 'package:re_highlight/languages/dart.dart';
import 'package:re_highlight/languages/go.dart';
import 'package:re_highlight/languages/ini.dart';
import 'package:re_highlight/languages/java.dart';
import 'package:re_highlight/languages/javascript.dart';
import 'package:re_highlight/languages/json.dart';
import 'package:re_highlight/languages/kotlin.dart';
import 'package:re_highlight/languages/markdown.dart';
import 'package:re_highlight/languages/python.dart';
import 'package:re_highlight/languages/rust.dart';
import 'package:re_highlight/languages/sql.dart';
import 'package:re_highlight/languages/swift.dart';
import 'package:re_highlight/languages/typescript.dart';
import 'package:re_highlight/languages/xml.dart';
import 'package:re_highlight/languages/yaml.dart';
import 'package:re_highlight/re_highlight.dart';

/// Mô tả ngôn ngữ lập trình suy ra từ đường dẫn tệp.
class CodeLanguageSpec {
  const CodeLanguageSpec({
    required this.id,
    required this.displayName,
    this.highlightMode,
    this.singleLineComment,
    this.multiLineCommentStart,
    this.multiLineCommentEnd,
    this.supportsCodeFolding = true,
  });

  /// Mã định danh ngắn (dùng làm khóa cho bộ tô cú pháp).
  final String id;

  /// Tên hiển thị trên thanh công cụ / trạng thái.
  final String displayName;

  /// Quy tắc tô cú pháp của `re_highlight` (`null` với văn bản thường).
  final Mode? highlightMode;

  /// Tiền tố chú thích một dòng (ví dụ `//`, `#`, `--`).
  final String? singleLineComment;

  /// Tiền tố chú thích nhiều dòng (ví dụ `/*`, `<!--`).
  final String? multiLineCommentStart;

  /// Hậu tố chú thích nhiều dòng (ví dụ `*/`, `-->`).
  final String? multiLineCommentEnd;

  /// Cho phép phân tích gấp khối ngoặc (`{}`, `[]`, `()`).
  final bool supportsCodeFolding;

  bool get hasSyntaxHighlight => highlightMode != null;

  /// Tạo bộ bật/tắt chú thích phù hợp với ngôn ngữ (hỗ trợ cả Ctrl+/ cho HTML/CSS/XML/MD).
  CodeCommentFormatter? buildCommentFormatter() {
    if (singleLineComment == null &&
        (multiLineCommentStart == null || multiLineCommentEnd == null)) {
      return null;
    }
    return _LanguageCommentFormatter(
      singleLinePrefix: singleLineComment,
      multiLinePrefix: multiLineCommentStart,
      multiLineSuffix: multiLineCommentEnd,
    );
  }
}

/// Mặc định cho tệp không nhận diện được ngôn ngữ.
const CodeLanguageSpec kPlainTextLanguage = CodeLanguageSpec(
  id: 'plaintext',
  displayName: 'Văn bản thường',
  supportsCodeFolding: false,
);

final CodeLanguageSpec _kDartLanguage = CodeLanguageSpec(
  id: 'dart',
  displayName: 'Dart',
  highlightMode: langDart,
  singleLineComment: '//',
  multiLineCommentStart: '/*',
  multiLineCommentEnd: '*/',
);

final CodeLanguageSpec _kGoLanguage = CodeLanguageSpec(
  id: 'go',
  displayName: 'Go',
  highlightMode: langGo,
  singleLineComment: '//',
  multiLineCommentStart: '/*',
  multiLineCommentEnd: '*/',
);

final CodeLanguageSpec _kRustLanguage = CodeLanguageSpec(
  id: 'rust',
  displayName: 'Rust',
  highlightMode: langRust,
  singleLineComment: '//',
  multiLineCommentStart: '/*',
  multiLineCommentEnd: '*/',
);

final CodeLanguageSpec _kJavaScriptLanguage = CodeLanguageSpec(
  id: 'javascript',
  displayName: 'JavaScript',
  highlightMode: langJavascript,
  singleLineComment: '//',
  multiLineCommentStart: '/*',
  multiLineCommentEnd: '*/',
);

final CodeLanguageSpec _kTypeScriptLanguage = CodeLanguageSpec(
  id: 'typescript',
  displayName: 'TypeScript',
  highlightMode: langTypescript,
  singleLineComment: '//',
  multiLineCommentStart: '/*',
  multiLineCommentEnd: '*/',
);

final CodeLanguageSpec _kTsxLanguage = CodeLanguageSpec(
  id: 'tsx',
  displayName: 'TSX',
  highlightMode: langTypescript,
  singleLineComment: '//',
  multiLineCommentStart: '/*',
  multiLineCommentEnd: '*/',
);

final CodeLanguageSpec _kJsonLanguage = CodeLanguageSpec(
  id: 'json',
  displayName: 'JSON',
  highlightMode: langJson,
);

final CodeLanguageSpec _kJsoncLanguage = CodeLanguageSpec(
  id: 'jsonc',
  displayName: 'JSONC',
  highlightMode: langJson,
  singleLineComment: '//',
  multiLineCommentStart: '/*',
  multiLineCommentEnd: '*/',
);

final CodeLanguageSpec _kYamlLanguage = CodeLanguageSpec(
  id: 'yaml',
  displayName: 'YAML',
  highlightMode: langYaml,
  singleLineComment: '#',
);

final CodeLanguageSpec _kTomlLanguage = CodeLanguageSpec(
  id: 'toml',
  displayName: 'TOML',
  highlightMode: langIni,
  singleLineComment: '#',
);

final CodeLanguageSpec _kMarkdownLanguage = CodeLanguageSpec(
  id: 'markdown',
  displayName: 'Markdown',
  highlightMode: langMarkdown,
  multiLineCommentStart: '<!--',
  multiLineCommentEnd: '-->',
  supportsCodeFolding: false,
);

final CodeLanguageSpec _kHtmlLanguage = CodeLanguageSpec(
  id: 'html',
  displayName: 'HTML',
  highlightMode: langXml,
  multiLineCommentStart: '<!--',
  multiLineCommentEnd: '-->',
);

final CodeLanguageSpec _kXmlLanguage = CodeLanguageSpec(
  id: 'xml',
  displayName: 'XML',
  highlightMode: langXml,
  multiLineCommentStart: '<!--',
  multiLineCommentEnd: '-->',
);

final CodeLanguageSpec _kCssLanguage = CodeLanguageSpec(
  id: 'css',
  displayName: 'CSS',
  highlightMode: langCss,
  multiLineCommentStart: '/*',
  multiLineCommentEnd: '*/',
);

final CodeLanguageSpec _kScssLanguage = CodeLanguageSpec(
  id: 'scss',
  displayName: 'SCSS',
  highlightMode: langCss,
  singleLineComment: '//',
  multiLineCommentStart: '/*',
  multiLineCommentEnd: '*/',
);

final CodeLanguageSpec _kPythonLanguage = CodeLanguageSpec(
  id: 'python',
  displayName: 'Python',
  highlightMode: langPython,
  singleLineComment: '#',
);

final CodeLanguageSpec _kShellLanguage = CodeLanguageSpec(
  id: 'bash',
  displayName: 'Shell',
  highlightMode: langBash,
  singleLineComment: '#',
);

final CodeLanguageSpec _kSqlLanguage = CodeLanguageSpec(
  id: 'sql',
  displayName: 'SQL',
  highlightMode: langSql,
  singleLineComment: '--',
  multiLineCommentStart: '/*',
  multiLineCommentEnd: '*/',
);

final CodeLanguageSpec _kKotlinLanguage = CodeLanguageSpec(
  id: 'kotlin',
  displayName: 'Kotlin',
  highlightMode: langKotlin,
  singleLineComment: '//',
  multiLineCommentStart: '/*',
  multiLineCommentEnd: '*/',
);

final CodeLanguageSpec _kSwiftLanguage = CodeLanguageSpec(
  id: 'swift',
  displayName: 'Swift',
  highlightMode: langSwift,
  singleLineComment: '//',
  multiLineCommentStart: '/*',
  multiLineCommentEnd: '*/',
);

final CodeLanguageSpec _kJavaLanguage = CodeLanguageSpec(
  id: 'java',
  displayName: 'Java',
  highlightMode: langJava,
  singleLineComment: '//',
  multiLineCommentStart: '/*',
  multiLineCommentEnd: '*/',
);

final CodeLanguageSpec _kCLanguage = CodeLanguageSpec(
  id: 'c',
  displayName: 'C',
  highlightMode: langC,
  singleLineComment: '//',
  multiLineCommentStart: '/*',
  multiLineCommentEnd: '*/',
);

final CodeLanguageSpec _kCppLanguage = CodeLanguageSpec(
  id: 'cpp',
  displayName: 'C++',
  highlightMode: langCpp,
  singleLineComment: '//',
  multiLineCommentStart: '/*',
  multiLineCommentEnd: '*/',
);

/// Xác định ngôn ngữ tô cú pháp và kiểu chú thích dựa trên đường dẫn hoặc tên tệp.
CodeLanguageSpec detectCodeLanguage(String filePath) {
  final normalized = filePath.replaceAll('\\', '/').trim();
  if (normalized.isEmpty) return kPlainTextLanguage;

  final baseName = normalized.split('/').last.toLowerCase();
  if (baseName.isEmpty) return kPlainTextLanguage;

  // Tên tệp đặc biệt không có đuôi chuẩn.
  if (baseName == 'makefile' ||
      baseName == 'gnumakefile' ||
      baseName == '.bashrc' ||
      baseName == '.zshrc' ||
      baseName == '.profile' ||
      baseName == '.env' ||
      baseName.startsWith('.env.')) {
    return _kShellLanguage;
  }

  final dotIndex = baseName.lastIndexOf('.');
  if (dotIndex <= 0 || dotIndex == baseName.length - 1) {
    return kPlainTextLanguage;
  }
  final ext = baseName.substring(dotIndex + 1);

  return switch (ext) {
    'dart' => _kDartLanguage,
    'go' => _kGoLanguage,
    'rs' => _kRustLanguage,
    'js' || 'mjs' || 'cjs' || 'jsx' => _kJavaScriptLanguage,
    'ts' || 'mts' || 'cts' => _kTypeScriptLanguage,
    'tsx' => _kTsxLanguage,
    'json' || 'arb' => _kJsonLanguage,
    'jsonc' => _kJsoncLanguage,
    'yaml' || 'yml' => _kYamlLanguage,
    'toml' || 'ini' || 'cfg' || 'conf' => _kTomlLanguage,
    'md' || 'markdown' || 'mdx' => _kMarkdownLanguage,
    'html' || 'htm' || 'xhtml' => _kHtmlLanguage,
    'xml' || 'svg' || 'plist' || 'xaml' => _kXmlLanguage,
    'css' => _kCssLanguage,
    'scss' || 'less' => _kScssLanguage,
    'py' || 'pyw' || 'pyi' => _kPythonLanguage,
    'sh' || 'bash' || 'zsh' || 'fish' => _kShellLanguage,
    'sql' => _kSqlLanguage,
    'kt' || 'kts' => _kKotlinLanguage,
    'swift' => _kSwiftLanguage,
    'java' => _kJavaLanguage,
    'c' || 'h' => _kCLanguage,
    'cpp' || 'cc' || 'cxx' || 'hpp' || 'hh' || 'hxx' => _kCppLanguage,
    _ => kPlainTextLanguage,
  };
}

/// Bộ định dạng chú thích bọc quanh [DefaultCodeCommentFormatter]:
/// - Nếu ngôn ngữ có chú thích một dòng (`//`, `#`, `--`), ủy quyền trực tiếp.
/// - Nếu chỉ có chú thích khối (`/* */`, `<!-- -->`), Ctrl+/ sẽ tự bọc/gỡ từng dòng chọn.
class _LanguageCommentFormatter implements CodeCommentFormatter {
  _LanguageCommentFormatter({
    this.singleLinePrefix,
    this.multiLinePrefix,
    this.multiLineSuffix,
  }) : _delegate = DefaultCodeCommentFormatter(
         singleLinePrefix: singleLinePrefix,
         multiLinePrefix: multiLinePrefix,
         multiLineSuffix: multiLineSuffix,
       );

  final String? singleLinePrefix;
  final String? multiLinePrefix;
  final String? multiLineSuffix;
  final DefaultCodeCommentFormatter _delegate;

  @override
  CodeLineEditingValue format(
    CodeLineEditingValue value,
    String indent,
    bool single,
  ) {
    if (!single || (singleLinePrefix != null && singleLinePrefix!.isNotEmpty)) {
      return _delegate.format(value, indent, single);
    }
    final prefix = multiLinePrefix;
    final suffix = multiLineSuffix;
    if (prefix == null || suffix == null) return value;

    final selection = value.selection;
    final startIdx = selection.startIndex;
    final endIdx = selection.endIndex;
    final lines = value.codeLines;

    final nonEmpty = <String>[];
    for (var i = startIdx; i <= endIdx; i++) {
      final t = lines[i].text.trim();
      if (t.isNotEmpty) nonEmpty.add(t);
    }
    final allCommented =
        nonEmpty.isNotEmpty &&
        nonEmpty.every((t) => t.startsWith(prefix) && t.endsWith(suffix));

    final newLines = CodeLines.from(lines);
    for (var i = startIdx; i <= endIdx; i++) {
      final line = newLines[i];
      final text = line.text;
      if (text.trim().isEmpty) continue;
      if (allCommented) {
        final lead = text.length - text.trimLeft().length;
        final trail = text.length - text.trimRight().length;
        var inner = text.substring(lead, text.length - trail);
        if (inner.startsWith('$prefix ')) {
          inner = inner.substring(prefix.length + 1);
        } else if (inner.startsWith(prefix)) {
          inner = inner.substring(prefix.length);
        }
        if (inner.endsWith(' $suffix')) {
          inner = inner.substring(0, inner.length - suffix.length - 1);
        } else if (inner.endsWith(suffix)) {
          inner = inner.substring(0, inner.length - suffix.length);
        }
        newLines[i] = line.copyWith(
          text:
              text.substring(0, lead) +
              inner +
              text.substring(text.length - trail),
        );
      } else {
        final lead = text.length - text.trimLeft().length;
        final leadingSpaces = text.substring(0, lead);
        final body = text.substring(lead);
        newLines[i] = line.copyWith(
          text: '$leadingSpaces$prefix $body $suffix',
        );
      }
    }

    final clampedBase = selection.baseOffset.clamp(
      0,
      newLines[selection.baseIndex].length,
    );
    final clampedExtent = selection.extentOffset.clamp(
      0,
      newLines[selection.extentIndex].length,
    );
    return value.copyWith(
      codeLines: newLines,
      selection: selection.copyWith(
        baseOffset: clampedBase,
        extentOffset: clampedExtent,
      ),
    );
  }
}
