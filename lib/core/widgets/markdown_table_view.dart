import 'package:material_ui/material_ui.dart';

/// Dữ liệu bảng Markdown đã bóc tách (chuẩn GFM).
class MarkdownTableData {
  const MarkdownTableData({
    required this.headers,
    required this.rows,
    required this.alignments,
    required this.nextIndex,
  });

  final List<String> headers;
  final List<List<String>> rows;
  final List<TextAlign> alignments;

  /// Chỉ số dòng đầu tiên sau bảng trong mảng `lines`.
  final int nextIndex;
}

final RegExp _separatorCellPattern = RegExp(r'^:?-{1,}:?$');

/// Tách một dòng bảng Markdown thành danh sách ô.
/// Tôn trọng pipe được escape (`\|`) và dấu `|` nằm trong inline code (`` `a | b` ``).
List<String> splitMarkdownTableRow(String rawLine) {
  var line = rawLine.trim();
  if (line.startsWith('|')) {
    line = line.substring(1);
  }
  if (line.endsWith('|') && !_isEscapedAt(line, line.length - 1)) {
    line = line.substring(0, line.length - 1);
  }

  final cells = <String>[];
  final buffer = StringBuffer();
  var inCode = false;
  var codeTicks = 0;

  for (int i = 0; i < line.length; i++) {
    final ch = line[i];

    // Giữ nguyên ký tự sau backslash; riêng `\|` đổi thành `|`.
    if (ch == r'\' && i + 1 < line.length) {
      final next = line[i + 1];
      if (next == '|') {
        buffer.write('|');
        i++;
        continue;
      }
      buffer.write(ch);
      buffer.write(next);
      i++;
      continue;
    }

    if (ch == '`') {
      int run = 1;
      while (i + run < line.length && line[i + run] == '`') {
        run++;
      }
      if (!inCode) {
        inCode = true;
        codeTicks = run;
      } else if (run == codeTicks) {
        inCode = false;
        codeTicks = 0;
      }
      buffer.write('`' * run);
      i += run - 1;
      continue;
    }

    if (ch == '|' && !inCode) {
      cells.add(buffer.toString().trim());
      buffer.clear();
      continue;
    }

    buffer.write(ch);
  }

  cells.add(buffer.toString().trim());
  return cells;
}

bool _isEscapedAt(String s, int index) {
  int backslashes = 0;
  for (int i = index - 1; i >= 0 && s[i] == r'\'; i--) {
    backslashes++;
  }
  return backslashes.isOdd;
}

bool _isValidSeparatorRow(String rawLine, int expectedCols) {
  final trimmed = rawLine.trim();
  if (!trimmed.contains('-') || !trimmed.contains('|')) return false;

  final cols = splitMarkdownTableRow(trimmed);
  if (cols.isEmpty || cols.length != expectedCols) return false;

  for (final col in cols) {
    final normalized = col.replaceAll(' ', '');
    if (!_separatorCellPattern.hasMatch(normalized)) return false;
  }
  return true;
}

/// Kiểm tra và bóc tách bảng Markdown GFM bắt đầu tại dòng [startIndex].
/// Trả về `null` nếu hai dòng đầu không tạo thành cặp header + separator hợp lệ.
MarkdownTableData? parseMarkdownTableAt(List<String> lines, int startIndex) {
  if (startIndex < 0 || startIndex + 1 >= lines.length) return null;

  final headerLine = lines[startIndex].trim();
  final separatorLine = lines[startIndex + 1].trim();
  if (!headerLine.contains('|')) return null;

  final headers = splitMarkdownTableRow(headerLine);
  if (headers.isEmpty) return null;
  if (!_isValidSeparatorRow(separatorLine, headers.length)) return null;

  final sepCols = splitMarkdownTableRow(separatorLine);
  final alignments = <TextAlign>[
    for (final sep in sepCols)
      if (sep.startsWith(':') && sep.endsWith(':') && sep.length >= 2)
        TextAlign.center
      else if (sep.endsWith(':'))
        TextAlign.right
      else
        TextAlign.left,
  ];

  final rows = <List<String>>[];
  int cursor = startIndex + 2;
  while (cursor < lines.length) {
    final rowLine = lines[cursor].trim();
    if (rowLine.isEmpty || !rowLine.contains('|')) break;

    final rawCells = splitMarkdownTableRow(rowLine);
    // Đệm ô trống hoặc cắt gọn để luôn khớp số cột của header.
    final normalizedRow = List<String>.generate(
      headers.length,
      (idx) => idx < rawCells.length ? rawCells[idx] : '',
      growable: false,
    );
    rows.add(normalizedRow);
    cursor++;
  }

  return MarkdownTableData(
    headers: headers,
    rows: rows,
    alignments: alignments,
    nextIndex: cursor,
  );
}

typedef MarkdownTableCellBuilder = Widget Function(
  BuildContext context,
  String text,
  TextAlign align,
  bool isHeader,
  double maxCellWidth,
);

/// Hiển thị bảng Markdown có bo góc, viền hairline, nền zebra nhẹ,
/// giới hạn bề rộng tối đa mỗi ô để tự xuống dòng gọn trên mobile,
/// và thanh cuộn ngang khi bảng rộng hơn khung chứa.
class MarkdownTableView extends StatefulWidget {
  const MarkdownTableView({
    super.key,
    required this.table,
    required this.isMobile,
    required this.cellBuilder,
  });

  final MarkdownTableData table;
  final bool isMobile;
  final MarkdownTableCellBuilder cellBuilder;

  @override
  State<MarkdownTableView> createState() => _MarkdownTableViewState();
}

class _MarkdownTableViewState extends State<MarkdownTableView> {
  final ScrollController _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final table = widget.table;
    if (table.headers.isEmpty) return const SizedBox.shrink();

    final colorScheme = Theme.of(context).colorScheme;
    final maxCellWidth = widget.isMobile ? 200.0 : 260.0;
    final horizontalPadding = widget.isMobile ? 10.0 : 12.0;
    final headerVerticalPadding = widget.isMobile ? 8.0 : 9.0;
    final cellVerticalPadding = widget.isMobile ? 7.0 : 7.5;

    return Container(
      key: const Key('markdown-table-view'),
      margin: const EdgeInsets.symmetric(vertical: 8),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: colorScheme.outlineVariant.withAlpha(135),
          width: 0.85,
        ),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(9.2),
        child: Scrollbar(
          controller: _scrollController,
          thumbVisibility: false,
          scrollbarOrientation: ScrollbarOrientation.bottom,
          child: SingleChildScrollView(
            controller: _scrollController,
            scrollDirection: Axis.horizontal,
            physics: const ClampingScrollPhysics(),
            child: Table(
              defaultVerticalAlignment: TableCellVerticalAlignment.middle,
              defaultColumnWidth: const IntrinsicColumnWidth(),
              border: TableBorder(
                horizontalInside: BorderSide(
                  color: colorScheme.outlineVariant.withAlpha(75),
                  width: 0.75,
                ),
                verticalInside: BorderSide(
                  color: colorScheme.outlineVariant.withAlpha(50),
                  width: 0.6,
                ),
              ),
              children: [
                TableRow(
                  decoration: BoxDecoration(
                    color: colorScheme.surfaceContainerHighest.withAlpha(175),
                    border: Border(
                      bottom: BorderSide(
                        color: colorScheme.outlineVariant.withAlpha(140),
                        width: 0.9,
                      ),
                    ),
                  ),
                  children: [
                    for (int c = 0; c < table.headers.length; c++)
                      Padding(
                        padding: EdgeInsets.symmetric(
                          horizontal: horizontalPadding,
                          vertical: headerVerticalPadding,
                        ),
                        child: ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: maxCellWidth),
                          child: widget.cellBuilder(
                            context,
                            table.headers[c],
                            c < table.alignments.length
                                ? table.alignments[c]
                                : TextAlign.left,
                            true,
                            maxCellWidth,
                          ),
                        ),
                      ),
                  ],
                ),
                for (int r = 0; r < table.rows.length; r++)
                  TableRow(
                    decoration: BoxDecoration(
                      color: r.isEven
                          ? colorScheme.surfaceContainerLowest
                          : colorScheme.surfaceContainerLow.withAlpha(90),
                    ),
                    children: [
                      for (int c = 0; c < table.headers.length; c++)
                        Padding(
                          padding: EdgeInsets.symmetric(
                            horizontal: horizontalPadding,
                            vertical: cellVerticalPadding,
                          ),
                          child: ConstrainedBox(
                            constraints: BoxConstraints(maxWidth: maxCellWidth),
                            child: c < table.rows[r].length
                                ? widget.cellBuilder(
                                    context,
                                    table.rows[r][c],
                                    c < table.alignments.length
                                        ? table.alignments[c]
                                        : TextAlign.left,
                                    false,
                                    maxCellWidth,
                                  )
                                : const SizedBox.shrink(),
                          ),
                        ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
