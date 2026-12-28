import 'package:flutter/foundation.dart';
import 'package:re_editor/re_editor.dart';

/// Ngưỡng kích thước tệp lớn để tự động giảm tải tô màu / gấp code (512 KB).
const int kLargeEditorFileBytes = 512 * 1024;

/// Ngưỡng số dòng lớn để tự động giảm tải tô màu / gấp code (15.000 dòng).
const int kLargeEditorFileLines = 15000;

/// Cỡ chữ mặc định và giới hạn phóng to / thu nhỏ của trình soạn thảo.
const double kDefaultEditorFontSize = 13.5;
const double kMinEditorFontSize = 10.0;
const double kMaxEditorFontSize = 28.0;
const double kEditorFontSizeStep = 1.0;

/// Bộ điều khiển trạng thái độc lập với mạng cho [CodeEditorPane].
///
/// Quản lý:
/// - Mốc nội dung đã lưu (`setBaseline` / `markSaved`) và cờ `isDirty` không cấp phát
///   lại toàn bộ chuỗi mỗi phím gõ.
/// - Giữ nguyên kiểu xuống dòng gốc (`\r\n` hoặc `\n`) và dòng kết thúc khi xuất `textForSave`.
/// - Hoàn tác / làm lại (`undo` / `redo`), tìm & thay thế (`showFind`), tới dòng (`goToLine`).
/// - Vị trí con trỏ 1-based (`cursorLine`, `cursorColumn`) cho thanh trạng thái.
class CodeEditorController extends ChangeNotifier {
  CodeEditorController({
    String? initialText,
    bool wordWrap = false,
    double fontSize = kDefaultEditorFontSize,
  }) : _wordWrapNotifier = ValueNotifier<bool>(wordWrap),
       _fontSizeNotifier = ValueNotifier<double>(
         fontSize.clamp(kMinEditorFontSize, kMaxEditorFontSize),
       ),
       _goToLineVisibleNotifier = ValueNotifier<bool>(false),
       _isLargeFileNotifier = ValueNotifier<bool>(false) {
    _lineController = CodeLineEditingController(
      options: const CodeLineOptions(
        lineBreak: TextLineBreak.lf,
        indentSize: 2,
      ),
    );
    _findController = CodeFindController(_lineController);
    _scrollController = CodeScrollController();
    _lineController.addListener(_onLineControllerChanged);

    if (initialText != null) {
      setBaseline(initialText);
    } else {
      _baselineLines = const [''];
      _lastCheckedCodeLines = _lineController.codeLines;
    }
  }

  late final CodeLineEditingController _lineController;
  late final CodeFindController _findController;
  late final CodeScrollController _scrollController;

  final ValueNotifier<bool> _wordWrapNotifier;
  final ValueNotifier<double> _fontSizeNotifier;
  final ValueNotifier<bool> _goToLineVisibleNotifier;
  final ValueNotifier<bool> _isLargeFileNotifier;

  List<String> _baselineLines = const [''];
  String _lineEnding = '\n';
  bool _isDirty = false;
  int _cursorLine = 1;
  int _cursorColumn = 1;
  CodeLines? _lastCheckedCodeLines;
  bool _suppressNotifications = false;
  bool _disposed = false;
  VoidCallback? _onRequestEditorFocus;

  /// Bộ điều khiển dòng nội bộ dùng cho [CodeEditorPane].
  CodeLineEditingController get rawLineController => _lineController;

  /// Bộ điều khiển tìm kiếm / thay thế nội bộ dùng cho [CodeEditorPane].
  CodeFindController get findController => _findController;

  /// Bộ điều khiển cuộn nội bộ dùng cho [CodeEditorPane].
  CodeScrollController get scrollController => _scrollController;

  /// Lắng nghe chế độ ngắt dòng để cập nhật cục bộ không rebuild toàn cây.
  ValueListenable<bool> get wordWrapListenable => _wordWrapNotifier;

  /// Lắng nghe cỡ chữ để cập nhật cục bộ.
  ValueListenable<double> get fontSizeListenable => _fontSizeNotifier;

  /// Lắng nghe trạng thái hiển thị thanh "Tới dòng".
  ValueListenable<bool> get goToLineVisibleListenable =>
      _goToLineVisibleNotifier;

  /// Lắng nghe cờ tệp lớn (tự tắt tô màu & phân tích gấp code để cuộn mượt).
  ValueListenable<bool> get isLargeFileListenable => _isLargeFileNotifier;

  /// Nội dung hiện tại chuẩn hóa xuống dòng bằng `\n`.
  String get text => _lineController.codeLines.asString(TextLineBreak.lf);

  /// Gán nội dung mới như một thao tác có thể hoàn tác (dùng cho thao tác lập trình / test).
  set text(String value) {
    final normalizedLines = _splitNormalizedLines(value);
    final codeLines = CodeLines.of(normalizedLines.map(CodeLine.new));
    _lineController.runRevocableOp(() {
      _lineController.value = CodeLineEditingValue(
        codeLines: codeLines,
        selection: const CodeLineSelection.zero(),
      );
    });
  }

  /// Nội dung xuất ra để lưu, giữ đúng kiểu xuống dòng gốc (`\r\n` hoặc `\n`)
  /// và không tự thêm hay cắt dòng cuối.
  String get textForSave {
    final lineBreak = _lineEnding == '\r\n'
        ? TextLineBreak.crlf
        : TextLineBreak.lf;
    return _lineController.codeLines.asString(lineBreak);
  }

  /// Kiểu xuống dòng gốc phát hiện khi nạp (`'\r\n'` hoặc `'\n'`).
  String get lineEnding => _lineEnding;

  /// Nhãn ngắn kiểu xuống dòng cho thanh trạng thái (`CRLF` hoặc `LF`).
  String get lineEndingLabel => _lineEnding == '\r\n' ? 'CRLF' : 'LF';

  /// Nội dung hiện tại có khác với mốc đã lưu gần nhất hay không.
  bool get isDirty => _isDirty;

  /// Có thể hoàn tác hay không.
  bool get canUndo => _lineController.canUndo;

  /// Có thể làm lại hay không.
  bool get canRedo => _lineController.canRedo;

  /// Số dòng hiện tại của con trỏ (bắt đầu từ 1, tính cả dòng trong khối gấp).
  int get cursorLine => _cursorLine;

  /// Số cột hiện tại của con trỏ (bắt đầu từ 1).
  int get cursorColumn => _cursorColumn;

  /// Tổng số dòng của tệp (tính cả dòng đang gấp).
  int get lineCount => _lineController.lineCount;

  /// Cờ tệp lớn (> 512 KB hoặc > 15.000 dòng).
  bool get isLargeFile => _isLargeFileNotifier.value;

  /// Trạng thái bật/tắt ngắt dòng tự động.
  bool get wordWrap => _wordWrapNotifier.value;

  set wordWrap(bool value) {
    if (_wordWrapNotifier.value == value) return;
    _wordWrapNotifier.value = value;
    notifyListeners();
  }

  void toggleWordWrap() => wordWrap = !wordWrap;

  /// Cỡ chữ hiện tại của trình soạn thảo.
  double get fontSize => _fontSizeNotifier.value;

  set fontSize(double value) {
    final clamped = value.clamp(kMinEditorFontSize, kMaxEditorFontSize);
    if (_fontSizeNotifier.value == clamped) return;
    _fontSizeNotifier.value = clamped;
    notifyListeners();
  }

  void zoomIn() => fontSize = _fontSizeNotifier.value + kEditorFontSizeStep;

  void zoomOut() => fontSize = _fontSizeNotifier.value - kEditorFontSizeStep;

  void resetZoom() => fontSize = kDefaultEditorFontSize;

  bool get isGoToLineVisible => _goToLineVisibleNotifier.value;

  /// Nạp nội dung từ tệp và đặt làm mốc "đã lưu" (xóa lịch sử undo/redo cũ).
  void setBaseline(String text) {
    final detectedEnding = _detectLineEnding(text);
    final lines = _splitNormalizedLines(text);
    final codeLines = CodeLines.of(lines.map(CodeLine.new));

    _suppressNotifications = true;
    try {
      _lineEnding = detectedEnding;
      _baselineLines = lines;
      _lineController.value = CodeLineEditingValue(
        codeLines: codeLines,
        selection: const CodeLineSelection.zero(),
      );
      _lineController.clearHistory();
      _lastCheckedCodeLines = _lineController.codeLines;
      _isDirty = false;
      _cursorLine = 1;
      _cursorColumn = 1;
      _isLargeFileNotifier.value =
          text.length > kLargeEditorFileBytes ||
          lines.length > kLargeEditorFileLines;
    } finally {
      _suppressNotifications = false;
    }
    notifyListeners();
  }

  /// Cập nhật mốc "đã lưu" bằng [savedText] vừa lưu thành công.
  ///
  /// Nếu người dùng vẫn tiếp tục sửa trong lúc lưu bất đồng bộ, `isDirty` sẽ
  /// so sánh nội dung hiện tại với [savedText] và giữ nguyên `true` cho đến khi khớp.
  void markSaved(String savedText) {
    _baselineLines = _splitNormalizedLines(savedText);
    if (savedText.contains('\r\n')) {
      _lineEnding = '\r\n';
    } else if (savedText.contains('\n')) {
      _lineEnding = '\n';
    }
    final currentLines = _lineController.codeLines;
    _lastCheckedCodeLines = currentLines;
    final nextDirty = !_matchesBaseline(currentLines);
    final dirtyChanged = nextDirty != _isDirty;
    _isDirty = nextDirty;
    if (dirtyChanged) {
      notifyListeners();
    } else {
      // Vẫn thông báo để caller đồng bộ nhãn trạng thái nếu cần (ví dụ lineEnding).
      notifyListeners();
    }
  }

  /// Hoàn tác một bước chỉnh sửa.
  void undo() {
    if (!canUndo) return;
    _lineController.undo();
  }

  /// Làm lại một bước vừa hoàn tác.
  void redo() {
    if (!canRedo) return;
    _lineController.redo();
  }

  /// Mở thanh tìm kiếm (hoặc tìm & thay thế khi `replace: true`).
  void showFind({bool replace = false}) {
    if (_goToLineVisibleNotifier.value) {
      _goToLineVisibleNotifier.value = false;
    }
    if (replace) {
      _findController.replaceMode();
    } else {
      _findController.findMode();
    }
  }

  /// Đóng thanh tìm kiếm.
  void hideFind() {
    _findController.close();
  }

  /// Mở thanh nhập "Tới dòng" (Ctrl/Cmd+G).
  void showGoToLine() {
    _goToLineVisibleNotifier.value = true;
  }

  /// Đóng thanh "Tới dòng".
  void hideGoToLine() {
    if (!_goToLineVisibleNotifier.value) return;
    _goToLineVisibleNotifier.value = false;
  }

  /// Di chuyển con trỏ và cuộn tới dòng [line] (1-based, tự kẹp trong `1..lineCount`).
  void goToLine(int line) {
    final total = lineCount;
    if (total <= 0) return;
    final targetRawIndex = (line.clamp(1, total)) - 1;

    // Nếu dòng nằm trong khối đã gấp, mở rộng từng tầng từ ngoài vào trong.
    for (var guard = 0; guard < 64; guard++) {
      final info = _lineController.lineIndex2Index(targetRawIndex);
      if (info.index < 0 || info.chunkIndex < 0) break;
      _lineController.expandChunk(info.index);
    }

    final resolved = _lineController.lineIndex2Index(targetRawIndex);
    final visualIndex = resolved.index >= 0
        ? resolved.index
        : targetRawIndex.clamp(0, _lineController.codeLines.length - 1);

    _lineController.selection = CodeLineSelection.collapsed(
      index: visualIndex,
      offset: 0,
    );
    _lineController.makeCursorCenterIfInvisible();
    _onRequestEditorFocus?.call();
  }

  /// Đăng ký callback yêu cầu focus lại vùng soạn thảo (nội bộ cho [CodeEditorPane]).
  void attachFocusRequester(VoidCallback? callback) {
    _onRequestEditorFocus = callback;
  }

  void _onLineControllerChanged() {
    if (_disposed || _suppressNotifications) return;

    final currentLines = _lineController.codeLines;
    if (!identical(currentLines, _lastCheckedCodeLines)) {
      _lastCheckedCodeLines = currentLines;
      _isDirty = !_matchesBaseline(currentLines);
      if (!_isLargeFileNotifier.value &&
          currentLines.lineCount > kLargeEditorFileLines) {
        _isLargeFileNotifier.value = true;
      }
    }

    final selection = _lineController.selection;
    final unfoldedIndex = _lineController.index2lineIndex(
      selection.extentIndex,
    );
    _cursorLine = (unfoldedIndex >= 0 ? unfoldedIndex : selection.extentIndex) +
        1;
    _cursorColumn = selection.extentOffset + 1;

    notifyListeners();
  }

  bool _matchesBaseline(CodeLines codeLines) {
    if (codeLines.lineCount != _baselineLines.length) return false;
    var index = 0;

    bool checkLine(CodeLine line) {
      if (index >= _baselineLines.length) return false;
      if (line.text != _baselineLines[index++]) return false;
      for (final child in line.chunks) {
        if (!checkLine(child)) return false;
      }
      return true;
    }

    for (final segment in codeLines.segments) {
      for (final line in segment.codeLines) {
        if (!checkLine(line)) return false;
      }
    }
    return index == _baselineLines.length;
  }

  static String _detectLineEnding(String text) {
    return text.contains('\r\n') ? '\r\n' : '\n';
  }

  static List<String> _splitNormalizedLines(String text) {
    if (text.isEmpty) return const [''];
    return text.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');
  }

  @override
  void dispose() {
    _disposed = true;
    _onRequestEditorFocus = null;
    _lineController.removeListener(_onLineControllerChanged);
    _findController.dispose();
    _lineController.dispose();
    _scrollController.dispose();
    _wordWrapNotifier.dispose();
    _fontSizeNotifier.dispose();
    _goToLineVisibleNotifier.dispose();
    _isLargeFileNotifier.dispose();
    super.dispose();
  }
}
