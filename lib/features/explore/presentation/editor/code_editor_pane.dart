import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/explore/presentation/editor/code_editor_controller.dart';
import 'package:muop_agent/features/explore/presentation/editor/code_language.dart';
import 'package:muop_agent/features/explore/presentation/editor/code_syntax_theme.dart';
import 'package:re_editor/re_editor.dart';

/// Widget trình soạn thảo mã nguồn kiểu VS Code, độc lập với tầng mạng.
///
/// Toàn bộ dữ liệu vào/ra đi qua [controller], [filePath], [readOnly], [onSave] và
/// [onDirtyChanged]. Phím tắt hỗ trợ cả Linux/Windows (`Ctrl`) và macOS (`Cmd`):
/// - `Ctrl/Cmd+S`: lưu (`onSave`)
/// - `Ctrl/Cmd+F` / `Ctrl/Cmd+H`: tìm kiếm / tìm & thay thế
/// - `Ctrl/Cmd+G`: tới dòng
/// - `Ctrl/Cmd+/`: bật/tắt chú thích dòng
/// - `Tab` / `Shift+Tab`: thụt lề / giảm thụt lề
/// - `Ctrl/Cmd+Z`, `Ctrl/Cmd+Shift+Z` / `Ctrl+Y`: hoàn tác / làm lại
/// - `Ctrl/Cmd + +/-/0`: tăng / giảm / đặt lại cỡ chữ
class CodeEditorPane extends StatefulWidget {
  const CodeEditorPane({
    super.key,
    required this.controller,
    required this.filePath,
    this.readOnly = false,
    this.onSave,
    this.onDirtyChanged,
  });

  final CodeEditorController controller;
  final String filePath;
  final bool readOnly;
  final VoidCallback? onSave;
  final ValueChanged<bool>? onDirtyChanged;

  @override
  State<CodeEditorPane> createState() => _CodeEditorPaneState();
}

class _CodeEditorPaneState extends State<CodeEditorPane> {
  final FocusNode _editorFocusNode = FocusNode(debugLabel: 'CodeEditorPane');
  late _ReadOnlyGuardController _guardedLineController;
  late CodeLanguageSpec _language;
  late CodeCommentFormatter? _commentFormatter;
  late bool _lastReportedDirty;

  @override
  void initState() {
    super.initState();
    _guardedLineController = _ReadOnlyGuardController(
      delegate: widget.controller.rawLineController,
      readOnly: widget.readOnly,
    );
    _language = detectCodeLanguage(widget.filePath);
    _commentFormatter = _language.buildCommentFormatter();
    _lastReportedDirty = widget.controller.isDirty;
    widget.controller.addListener(_onControllerChanged);
    widget.controller.attachFocusRequester(_requestEditorFocus);
  }

  @override
  void didUpdateWidget(covariant CodeEditorPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.filePath != widget.filePath) {
      _language = detectCodeLanguage(widget.filePath);
      _commentFormatter = _language.buildCommentFormatter();
    }
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      oldWidget.controller.attachFocusRequester(null);
      _guardedLineController = _ReadOnlyGuardController(
        delegate: widget.controller.rawLineController,
        readOnly: widget.readOnly,
      );
      _lastReportedDirty = widget.controller.isDirty;
      widget.controller.addListener(_onControllerChanged);
      widget.controller.attachFocusRequester(_requestEditorFocus);
    }
    if (oldWidget.readOnly != widget.readOnly) {
      _guardedLineController.readOnly = widget.readOnly;
      if (widget.readOnly && _editorFocusNode.hasFocus) {
        // Đóng phiên nhập IME nếu đang mở khi chuyển sang chế độ chỉ đọc.
        _editorFocusNode.unfocus();
      }
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    widget.controller.attachFocusRequester(null);
    _editorFocusNode.dispose();
    super.dispose();
  }

  void _onControllerChanged() {
    final dirty = widget.controller.isDirty;
    if (dirty != _lastReportedDirty) {
      _lastReportedDirty = dirty;
      widget.onDirtyChanged?.call(dirty);
    }
  }

  void _requestEditorFocus() {
    if (!mounted) return;
    _editorFocusNode.requestFocus();
  }

  void _handleSave() {
    if (widget.readOnly) return;
    widget.onSave?.call();
  }

  void _toggleSingleLineComment() {
    if (widget.readOnly) return;
    final formatter = _commentFormatter;
    if (formatter == null) return;
    final raw = widget.controller.rawLineController;
    final formatted = formatter.format(raw.value, raw.options.indent, true);
    raw.runRevocableOp(() {
      raw.value = formatted;
    });
  }

  /// Lớp phím tắt dự phòng gắn quanh [CodeEditor] cho các nền tảng mà `re_editor`
  /// không gắn `_CodeShortcuts` nội bộ (Android/iOS, hoặc test đổi `TargetPlatform`).
  /// Trên Desktop thật, `_CodeShortcuts` bên trong [CodeEditor] nhận sự kiện trước
  /// và tiêu thụ nên không bao giờ kích hoạt trùng.
  Widget _wrapEditorShortcutFallback(Widget child) {
    return Shortcuts(
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.slash, control: true):
            _MobileToggleCommentIntent(),
        SingleActivator(LogicalKeyboardKey.slash, meta: true):
            _MobileToggleCommentIntent(),
        SingleActivator(LogicalKeyboardKey.tab): _MobileIndentIntent(),
        SingleActivator(LogicalKeyboardKey.tab, shift: true):
            _MobileOutdentIntent(),
        SingleActivator(LogicalKeyboardKey.keyZ, control: true):
            _MobileUndoIntent(),
        SingleActivator(LogicalKeyboardKey.keyZ, meta: true):
            _MobileUndoIntent(),
        SingleActivator(LogicalKeyboardKey.keyZ, control: true, shift: true):
            _MobileRedoIntent(),
        SingleActivator(LogicalKeyboardKey.keyZ, meta: true, shift: true):
            _MobileRedoIntent(),
        SingleActivator(LogicalKeyboardKey.keyY, control: true):
            _MobileRedoIntent(),
      },
      child: Actions(
        actions: {
          _MobileToggleCommentIntent: _FocusedEditorAction(
            isEnabledCheck: () => _editorFocusNode.hasFocus && !widget.readOnly,
            onInvokeCallback: _toggleSingleLineComment,
          ),
          _MobileIndentIntent: _FocusedEditorAction(
            isEnabledCheck: () => _editorFocusNode.hasFocus && !widget.readOnly,
            onInvokeCallback: widget.controller.rawLineController.applyIndent,
          ),
          _MobileOutdentIntent: _FocusedEditorAction(
            isEnabledCheck: () => _editorFocusNode.hasFocus && !widget.readOnly,
            onInvokeCallback: widget.controller.rawLineController.applyOutdent,
          ),
          _MobileUndoIntent: _FocusedEditorAction(
            isEnabledCheck: () => _editorFocusNode.hasFocus && !widget.readOnly,
            onInvokeCallback: widget.controller.undo,
          ),
          _MobileRedoIntent: _FocusedEditorAction(
            isEnabledCheck: () => _editorFocusNode.hasFocus && !widget.readOnly,
            onInvokeCallback: widget.controller.redo,
          ),
        },
        child: child,
      ),
    );
  }

  Map<ShortcutActivator, VoidCallback> _buildOuterShortcuts() {
    final isMac = defaultTargetPlatform == TargetPlatform.macOS;
    return {
      SingleActivator(
        LogicalKeyboardKey.keyS,
        control: !isMac,
        meta: isMac,
      ): _handleSave,
      SingleActivator(
        LogicalKeyboardKey.keyG,
        control: !isMac,
        meta: isMac,
      ): widget.controller.showGoToLine,
      SingleActivator(
        LogicalKeyboardKey.keyF,
        control: !isMac,
        meta: isMac,
      ): () => widget.controller.showFind(),
      SingleActivator(
        LogicalKeyboardKey.keyH,
        control: !isMac,
        meta: isMac,
      ): () {
        if (!widget.readOnly) {
          widget.controller.showFind(replace: true);
        } else {
          widget.controller.showFind();
        }
      },
      SingleActivator(
        LogicalKeyboardKey.equal,
        control: !isMac,
        meta: isMac,
      ): widget.controller.zoomIn,
      SingleActivator(
        LogicalKeyboardKey.equal,
        shift: true,
        control: !isMac,
        meta: isMac,
      ): widget.controller.zoomIn,
      SingleActivator(
        LogicalKeyboardKey.add,
        control: !isMac,
        meta: isMac,
      ): widget.controller.zoomIn,
      SingleActivator(
        LogicalKeyboardKey.numpadAdd,
        control: !isMac,
        meta: isMac,
      ): widget.controller.zoomIn,
      SingleActivator(
        LogicalKeyboardKey.minus,
        control: !isMac,
        meta: isMac,
      ): widget.controller.zoomOut,
      SingleActivator(
        LogicalKeyboardKey.numpadSubtract,
        control: !isMac,
        meta: isMac,
      ): widget.controller.zoomOut,
      SingleActivator(
        LogicalKeyboardKey.digit0,
        control: !isMac,
        meta: isMac,
      ): widget.controller.resetZoom,
      SingleActivator(
        LogicalKeyboardKey.numpad0,
        control: !isMac,
        meta: isMac,
      ): widget.controller.resetZoom,
    };
  }

  @override
  Widget build(BuildContext context) {
    final palette = CodeEditorPalette.of(context);
    final animDuration = reduceMotionOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 160);

    return CallbackShortcuts(
      bindings: _buildOuterShortcuts(),
      child: ColoredBox(
        color: palette.background,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _EditorUtilityBar(
              controller: widget.controller,
              language: _language,
              readOnly: widget.readOnly,
              palette: palette,
            ),
            ValueListenableBuilder<bool>(
              valueListenable: widget.controller.goToLineVisibleListenable,
              builder: (context, visible, _) {
                return AnimatedSize(
                  duration: animDuration,
                  curve: Curves.easeOutCubic,
                  alignment: Alignment.topCenter,
                  child: visible
                      ? _GoToLineBar(
                          controller: widget.controller,
                          palette: palette,
                          onDismiss: () {
                            widget.controller.hideGoToLine();
                            _requestEditorFocus();
                          },
                        )
                      : const SizedBox.shrink(),
                );
              },
            ),
            Expanded(
              child: ListenableBuilder(
                listenable: Listenable.merge([
                  widget.controller.wordWrapListenable,
                  widget.controller.fontSizeListenable,
                  widget.controller.isLargeFileListenable,
                ]),
                builder: (context, _) {
                  final wordWrap = widget.controller.wordWrap;
                  final fontSize = widget.controller.fontSize;
                  final isLargeFile = widget.controller.isLargeFile;
                  final enableFolding =
                      !isLargeFile && _language.supportsCodeFolding;

                  final highlightTheme = isLargeFile
                      ? null
                      : buildCodeHighlightTheme(
                          context: context,
                          language: _language,
                        );

                  return _wrapEditorShortcutFallback(
                    CodeEditor(
                      controller: _guardedLineController,
                      findController: widget.controller.findController,
                      scrollController: widget.controller.scrollController,
                    focusNode: _editorFocusNode,
                    autofocus: false,
                    readOnly: widget.readOnly,
                    showCursorWhenReadOnly: true,
                    wordWrap: wordWrap,
                    autocompleteSymbols: !widget.readOnly,
                    maxLengthSingleLineRendering: 2000,
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
                    chunkAnalyzer: enableFolding
                        ? const DefaultCodeChunkAnalyzer()
                        : const NonCodeChunkAnalyzer(),
                    commentFormatter: _commentFormatter,
                    shortcutsActivatorsBuilder:
                        const _AppCodeShortcutsActivatorsBuilder(),
                    shortcutOverrideActions: {
                      CodeShortcutSaveIntent:
                          CallbackAction<CodeShortcutSaveIntent>(
                            onInvoke: (_) {
                              _handleSave();
                              return null;
                            },
                          ),
                    },
                    style: CodeEditorStyle(
                      fontSize: fontSize,
                      fontFamily: 'monospace',
                      fontHeight: 1.5,
                      textColor: palette.text,
                      hintTextColor: palette.hintText,
                      backgroundColor: palette.background,
                      selectionColor: palette.selection,
                      highlightColor: palette.matchHighlight,
                      cursorColor: palette.cursor,
                      cursorWidth: 2.0,
                      cursorLineColor: palette.currentLineHighlight,
                      chunkIndicatorColor: palette.chunkIndicator,
                      codeTheme: highlightTheme,
                    ),
                    leadingDivider: VerticalDivider(
                      width: 1,
                      thickness: 1,
                      color: palette.gutterDivider,
                    ),
                    indicatorBuilder:
                        (context, editingController, chunkController, notifier) {
                          return ColoredBox(
                            color: palette.gutterBackground,
                            child: Padding(
                              padding: const EdgeInsets.only(left: 6, right: 4),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  DefaultCodeLineNumber(
                                    controller: editingController,
                                    notifier: notifier,
                                    minNumberCount: 3,
                                    textStyle: TextStyle(
                                      fontFamily: 'monospace',
                                      fontSize: fontSize,
                                      height: 1.5,
                                      color: palette.lineNumber,
                                    ),
                                    focusedTextStyle: TextStyle(
                                      fontFamily: 'monospace',
                                      fontSize: fontSize,
                                      height: 1.5,
                                      fontWeight: FontWeight.w600,
                                      color: palette.activeLineNumber,
                                    ),
                                  ),
                                  if (enableFolding)
                                    DefaultCodeChunkIndicator(
                                      width: 18,
                                      controller: chunkController,
                                      notifier: notifier,
                                      painter: DefaultCodeChunkIndicatorPainter(
                                        color: palette.chunkIndicator,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          );
                        },
                    scrollbarBuilder: (context, child, details) {
                      final orientation = details.direction == AxisDirection.down
                          ? ScrollbarOrientation.right
                          : details.direction == AxisDirection.right
                          ? ScrollbarOrientation.bottom
                          : null;
                      return RawScrollbar(
                        controller: details.controller,
                        scrollbarOrientation: orientation,
                        thumbColor: palette.scrollbarThumb,
                        radius: const Radius.circular(6),
                        thickness: 7,
                        crossAxisMargin: 2,
                        child: child,
                      );
                    },
                    findBuilder: (context, findController, readOnly) {
                      return _CodeFindBar(
                        controller: findController,
                        readOnly: readOnly,
                        palette: palette,
                        onCloseAndRefocus: _requestEditorFocus,
                      );
                    },
                  ),
                );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Tùy biến phím tắt so với mặc định của `re_editor`:
/// - Thay thế bằng `Ctrl+H` (Linux/Windows) và `Cmd+H` / `Cmd+Alt+F` (macOS).
/// - Làm lại hỗ trợ thêm `Ctrl+Y` trên Linux/Windows.
class _AppCodeShortcutsActivatorsBuilder
    extends DefaultCodeShortcutsActivatorsBuilder {
  const _AppCodeShortcutsActivatorsBuilder();

  @override
  List<ShortcutActivator>? build(CodeShortcutType type) {
    final isMac = defaultTargetPlatform == TargetPlatform.macOS;
    if (type == CodeShortcutType.replace) {
      return isMac
          ? const [
              SingleActivator(LogicalKeyboardKey.keyH, meta: true),
              SingleActivator(LogicalKeyboardKey.keyF, meta: true, alt: true),
            ]
          : const [
              SingleActivator(LogicalKeyboardKey.keyH, control: true),
            ];
    }
    if (type == CodeShortcutType.redo && !isMac) {
      return const [
        SingleActivator(LogicalKeyboardKey.keyZ, control: true, shift: true),
        SingleActivator(LogicalKeyboardKey.keyY, control: true),
      ];
    }
    return super.build(type);
  }
}

/// Thanh tiện ích gọn phía trên trình soạn thảo (ngôn ngữ, chỉ đọc, ngắt dòng, cỡ chữ, tìm, tới dòng).
class _EditorUtilityBar extends StatelessWidget {
  const _EditorUtilityBar({
    required this.controller,
    required this.language,
    required this.readOnly,
    required this.palette,
  });

  final CodeEditorController controller;
  final CodeLanguageSpec language;
  final bool readOnly;
  final CodeEditorPalette palette;

  @override
  Widget build(BuildContext context) {
    final isMac = defaultTargetPlatform == TargetPlatform.macOS;
    final mod = isMac ? 'Cmd' : 'Ctrl';

    return Container(
      height: 32,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: palette.gutterBackground,
        border: Border(bottom: BorderSide(color: palette.barBorder, width: 0.8)),
      ),
      child: Row(
        children: [
          Text(
            language.displayName,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: palette.activeLineNumber,
              fontWeight: FontWeight.w600,
            ),
          ),
          if (readOnly) ...[
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: palette.badgeBackground,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.lock_outline_rounded,
                    size: 11,
                    color: palette.badgeForeground,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    'Chỉ đọc',
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: palette.badgeForeground,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ],
          ValueListenableBuilder<bool>(
            valueListenable: controller.isLargeFileListenable,
            builder: (context, isLarge, _) {
              if (!isLarge) return const SizedBox.shrink();
              return Padding(
                padding: const EdgeInsets.only(left: 8),
                child: Tooltip(
                  message:
                      'Tệp lớn — tạm tắt tô màu và gấp code để giữ thao tác mượt',
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: palette.badgeBackground,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      'Tệp lớn',
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: palette.badgeForeground,
                        fontSize: 10.5,
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
          const Spacer(),
          _MiniIconButton(
            tooltip: 'Tìm kiếm ($mod+F)',
            icon: Icons.search_rounded,
            palette: palette,
            onPressed: () => controller.showFind(),
          ),
          _MiniIconButton(
            tooltip: 'Tới dòng ($mod+G)',
            icon: Icons.format_list_numbered_rounded,
            palette: palette,
            onPressed: controller.showGoToLine,
          ),
          ValueListenableBuilder<bool>(
            valueListenable: controller.wordWrapListenable,
            builder: (context, wrap, _) {
              return _MiniIconButton(
                tooltip: wrap ? 'Tắt ngắt dòng' : 'Bật ngắt dòng',
                icon: Icons.wrap_text_rounded,
                active: wrap,
                palette: palette,
                onPressed: controller.toggleWordWrap,
              );
            },
          ),
          const SizedBox(width: 4),
          _MiniIconButton(
            tooltip: 'Thu nhỏ chữ ($mod+-)',
            icon: Icons.remove_rounded,
            palette: palette,
            onPressed: controller.zoomOut,
          ),
          ValueListenableBuilder<double>(
            valueListenable: controller.fontSizeListenable,
            builder: (context, size, _) {
              return Tooltip(
                message: 'Đặt lại cỡ chữ ($mod+0)',
                child: InkWell(
                  onTap: controller.resetZoom,
                  borderRadius: BorderRadius.circular(4),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 2,
                    ),
                    child: Text(
                      size % 1 == 0
                          ? '${size.toInt()}'
                          : size.toStringAsFixed(1),
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        fontFamily: 'monospace',
                        color: palette.lineNumber,
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
          _MiniIconButton(
            tooltip: 'Phóng to chữ ($mod++)',
            icon: Icons.add_rounded,
            palette: palette,
            onPressed: controller.zoomIn,
          ),
        ],
      ),
    );
  }
}

/// Thanh tới dòng (`Ctrl/Cmd+G`) mở ngay trong khung soạn thảo.
class _GoToLineBar extends StatefulWidget {
  const _GoToLineBar({
    required this.controller,
    required this.palette,
    required this.onDismiss,
  });

  final CodeEditorController controller;
  final CodeEditorPalette palette;
  final VoidCallback onDismiss;

  @override
  State<_GoToLineBar> createState() => _GoToLineBarState();
}

class _GoToLineBarState extends State<_GoToLineBar> {
  final TextEditingController _inputController = TextEditingController();
  final FocusNode _focusNode = FocusNode(debugLabel: 'CodeGoToLineInput');
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _inputController.text = '${widget.controller.cursorLine}';
    _inputController.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _inputController.text.length,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focusNode.requestFocus();
    });
  }

  @override
  void dispose() {
    _inputController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _submit() {
    final parsed = int.tryParse(_inputController.text.trim());
    final maxLine = widget.controller.lineCount;
    if (parsed == null || parsed < 1 || parsed > maxLine) {
      setState(() {
        _errorText = 'Nhập số dòng từ 1 đến $maxLine';
      });
      return;
    }
    widget.controller.goToLine(parsed);
    widget.onDismiss();
  }

  @override
  Widget build(BuildContext context) {
    final palette = widget.palette;
    final maxLine = widget.controller.lineCount;

    return CodeEditorTapRegion(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: palette.barBackground,
          border: Border(
            bottom: BorderSide(color: palette.barBorder, width: 0.8),
          ),
        ),
        child: Focus(
          onKeyEvent: (node, event) {
            if (event is KeyDownEvent &&
                event.logicalKey == LogicalKeyboardKey.escape) {
              widget.onDismiss();
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: Row(
            children: [
              Text(
                'Tới dòng:',
                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  color: palette.activeLineNumber,
                  fontWeight: FontWeight.w500,
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 150,
                height: 28,
                child: TextField(
                  key: const Key('code_editor_goto_line_input'),
                  controller: _inputController,
                  focusNode: _focusNode,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12.5,
                    color: palette.text,
                  ),
                  decoration: InputDecoration(
                    hintText: '1..$maxLine',
                    hintStyle: TextStyle(
                      fontSize: 12,
                      color: palette.hintText,
                    ),
                    filled: true,
                    fillColor: palette.inputFill,
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 6,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(6),
                      borderSide: BorderSide(color: palette.barBorder),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(6),
                      borderSide: BorderSide(color: palette.barBorder),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(6),
                      borderSide: BorderSide(color: palette.cursor, width: 1.2),
                    ),
                  ),
                  onChanged: (_) {
                    if (_errorText != null) {
                      setState(() => _errorText = null);
                    }
                  },
                  onSubmitted: (_) => _submit(),
                ),
              ),
              const SizedBox(width: 6),
              TextButton(
                onPressed: _submit,
                style: TextButton.styleFrom(
                  minimumSize: const Size(0, 28),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                ),
                child: const Text('Đi tới'),
              ),
              if (_errorText != null) ...[
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    _errorText!,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: palette.errorText,
                    ),
                  ),
                ),
              ] else
                const Spacer(),
              _MiniIconButton(
                tooltip: 'Đóng (Esc)',
                icon: Icons.close_rounded,
                palette: palette,
                onPressed: widget.onDismiss,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Thanh tìm kiếm và thay thế (`Ctrl/Cmd+F`, `Ctrl/Cmd+H`) gắn phía trên trình soạn thảo.
class _CodeFindBar extends StatelessWidget implements PreferredSizeWidget {
  const _CodeFindBar({
    required this.controller,
    required this.readOnly,
    required this.palette,
    required this.onCloseAndRefocus,
  });

  final CodeFindController controller;
  final bool readOnly;
  final CodeEditorPalette palette;
  final VoidCallback onCloseAndRefocus;

  static const double _singleRowHeight = 40.0;
  static const double _doubleRowHeight = 76.0;

  @override
  Size get preferredSize {
    final val = controller.value;
    if (val == null) return Size.zero;
    final showReplace = !readOnly && val.replaceMode;
    return Size.fromHeight(showReplace ? _doubleRowHeight : _singleRowHeight);
  }

  void _close() {
    controller.close();
    onCloseAndRefocus();
  }

  String _matchCountLabel(CodeFindValue value) {
    if (value.option.pattern.isEmpty) return '';
    if (value.searching) return 'Đang tìm…';
    final result = value.result;
    if (result == null || result.matches.isEmpty) return '0/0';
    return '${result.index + 1}/${result.matches.length}';
  }

  @override
  Widget build(BuildContext context) {
    final value = controller.value;
    if (value == null) return const SizedBox.shrink();

    final showReplace = !readOnly && value.replaceMode;
    final hasMatches = (value.result?.matches.isNotEmpty ?? false);
    final matchLabel = _matchCountLabel(value);

    return CodeEditorTapRegion(
      child: Material(
        color: palette.barBackground,
        child: Container(
          height: preferredSize.height,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: palette.barBackground,
            border: Border(
              bottom: BorderSide(color: palette.barBorder, width: 0.9),
            ),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Row(
                children: [
                  if (!readOnly) ...[
                    _MiniIconButton(
                      tooltip: showReplace
                          ? 'Thu gọn thay thế'
                          : 'Mở rộng thay thế',
                      icon: showReplace
                          ? Icons.keyboard_arrow_down_rounded
                          : Icons.keyboard_arrow_right_rounded,
                      palette: palette,
                      onPressed: controller.toggleMode,
                    ),
                    const SizedBox(width: 4),
                  ],
                  Expanded(
                    child: SizedBox(
                      height: 28,
                      child: Focus(
                        onKeyEvent: (node, event) {
                          if (event is! KeyDownEvent) {
                            return KeyEventResult.ignored;
                          }
                          if (event.logicalKey == LogicalKeyboardKey.escape) {
                            _close();
                            return KeyEventResult.handled;
                          }
                          if (event.logicalKey == LogicalKeyboardKey.enter ||
                              event.logicalKey ==
                                  LogicalKeyboardKey.numpadEnter) {
                            if (HardwareKeyboard.instance.isShiftPressed) {
                              controller.previousMatch();
                            } else {
                              controller.nextMatch();
                            }
                            return KeyEventResult.handled;
                          }
                          return KeyEventResult.ignored;
                        },
                        child: TextField(
                          key: const Key('code_editor_find_input'),
                          controller: controller.findInputController,
                          focusNode: controller.findInputFocusNode,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 12.5,
                            color: palette.text,
                          ),
                          decoration: _compactInputDecoration(
                            palette: palette,
                            hintText: 'Tìm kiếm…',
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (matchLabel.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Text(
                        matchLabel,
                        key: const Key('code_editor_find_count'),
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          fontFamily: 'monospace',
                          color: hasMatches || value.searching
                              ? palette.activeLineNumber
                              : palette.errorText,
                        ),
                      ),
                    )
                  else
                    const SizedBox(width: 6),
                  _ToggleTextChip(
                    label: 'Aa',
                    tooltip: 'Phân biệt chữ hoa/thường',
                    active: value.option.caseSensitive,
                    palette: palette,
                    onPressed: controller.toggleCaseSensitive,
                  ),
                  const SizedBox(width: 2),
                  _ToggleTextChip(
                    label: '.*',
                    tooltip: 'Biểu thức chính quy (Regex)',
                    active: value.option.regex,
                    palette: palette,
                    onPressed: controller.toggleRegex,
                  ),
                  const SizedBox(width: 4),
                  _MiniIconButton(
                    tooltip: 'Khớp trước (Shift+Enter)',
                    icon: Icons.keyboard_arrow_up_rounded,
                    palette: palette,
                    onPressed: hasMatches ? controller.previousMatch : null,
                  ),
                  _MiniIconButton(
                    tooltip: 'Khớp tiếp (Enter)',
                    icon: Icons.keyboard_arrow_down_rounded,
                    palette: palette,
                    onPressed: hasMatches ? controller.nextMatch : null,
                  ),
                  _MiniIconButton(
                    tooltip: 'Đóng (Esc)',
                    icon: Icons.close_rounded,
                    palette: palette,
                    onPressed: _close,
                  ),
                ],
              ),
              if (showReplace) ...[
                const SizedBox(height: 6),
                Row(
                  children: [
                    const SizedBox(width: 30),
                    Expanded(
                      child: SizedBox(
                        height: 28,
                        child: Focus(
                          onKeyEvent: (node, event) {
                            if (event is KeyDownEvent &&
                                event.logicalKey == LogicalKeyboardKey.escape) {
                              _close();
                              return KeyEventResult.handled;
                            }
                            return KeyEventResult.ignored;
                          },
                          child: TextField(
                            key: const Key('code_editor_replace_input'),
                            controller: controller.replaceInputController,
                            focusNode: controller.replaceInputFocusNode,
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 12.5,
                              color: palette.text,
                            ),
                            decoration: _compactInputDecoration(
                              palette: palette,
                              hintText: 'Thay thế bằng…',
                            ),
                            onSubmitted: (_) {
                              if (hasMatches) controller.replaceMatch();
                            },
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    _CompactActionButton(
                      label: 'Thay thế',
                      palette: palette,
                      onPressed: hasMatches ? controller.replaceMatch : null,
                    ),
                    const SizedBox(width: 4),
                    _CompactActionButton(
                      label: 'Tất cả',
                      tooltip: 'Thay thế tất cả',
                      palette: palette,
                      onPressed: hasMatches
                          ? controller.replaceAllMatches
                          : null,
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  InputDecoration _compactInputDecoration({
    required CodeEditorPalette palette,
    required String hintText,
  }) {
    return InputDecoration(
      hintText: hintText,
      hintStyle: TextStyle(fontSize: 12, color: palette.hintText),
      filled: true,
      fillColor: palette.inputFill,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(6),
        borderSide: BorderSide(color: palette.barBorder),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(6),
        borderSide: BorderSide(color: palette.barBorder),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(6),
        borderSide: BorderSide(color: palette.cursor, width: 1.2),
      ),
    );
  }
}

class _MiniIconButton extends StatelessWidget {
  const _MiniIconButton({
    required this.tooltip,
    required this.icon,
    required this.palette,
    required this.onPressed,
    this.active = false,
  });

  final String tooltip;
  final IconData icon;
  final CodeEditorPalette palette;
  final VoidCallback? onPressed;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null;
    final fg = active
        ? palette.activeToggleForeground
        : enabled
        ? palette.activeLineNumber
        : palette.lineNumber.withValues(alpha: 0.45);

    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(5),
        child: Container(
          width: 26,
          height: 24,
          alignment: Alignment.center,
          decoration: active
              ? BoxDecoration(
                  color: palette.activeToggleBackground,
                  borderRadius: BorderRadius.circular(5),
                )
              : null,
          child: Icon(icon, size: 15, color: fg),
        ),
      ),
    );
  }
}

class _ToggleTextChip extends StatelessWidget {
  const _ToggleTextChip({
    required this.label,
    required this.tooltip,
    required this.active,
    required this.palette,
    required this.onPressed,
  });

  final String label;
  final String tooltip;
  final bool active;
  final CodeEditorPalette palette;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(5),
        child: Container(
          height: 24,
          padding: const EdgeInsets.symmetric(horizontal: 6),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? palette.activeToggleBackground : null,
            borderRadius: BorderRadius.circular(5),
            border: Border.all(
              color: active ? palette.cursor : palette.barBorder,
              width: 0.8,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: active
                  ? palette.activeToggleForeground
                  : palette.lineNumber,
            ),
          ),
        ),
      ),
    );
  }
}

class _CompactActionButton extends StatelessWidget {
  const _CompactActionButton({
    required this.label,
    required this.palette,
    required this.onPressed,
    this.tooltip,
  });

  final String label;
  final String? tooltip;
  final CodeEditorPalette palette;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null;
    final button = InkWell(
      onTap: onPressed,
      borderRadius: BorderRadius.circular(6),
      child: Container(
        height: 26,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: enabled ? palette.badgeBackground : palette.inputFill,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: palette.barBorder, width: 0.8),
        ),
        child: Text(
          label,
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
            color: enabled
                ? palette.badgeForeground
                : palette.lineNumber.withValues(alpha: 0.5),
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
    if (tooltip != null) {
      return Tooltip(message: tooltip!, child: button);
    }
    return button;
  }
}

/// Bộ bọc chặn tuyệt đối mọi thao tác chỉnh sửa khi `readOnly == true` trên mọi nền tảng
/// (khắc phục việc `re_editor` trên Android/iOS không kiểm tra `readOnly` trong `Focus.onKey`).
class _ReadOnlyGuardController extends CodeLineEditingControllerDelegate {
  _ReadOnlyGuardController({
    required super.delegate,
    required this.readOnly,
  });

  bool readOnly;

  @override
  set value(CodeLineEditingValue newValue) {
    if (readOnly && !identical(newValue.codeLines, codeLines)) {
      super.selection = newValue.selection;
      return;
    }
    super.value = newValue;
  }

  @override
  set codeLines(CodeLines value) {
    if (readOnly) return;
    super.codeLines = value;
  }

  @override
  set text(String value) {
    if (readOnly) return;
    super.text = value;
  }

  @override
  set textAsync(String value) {
    if (readOnly) return;
    super.textAsync = value;
  }

  @override
  void edit(TextEditingValue newValue) {
    if (readOnly) return;
    super.edit(newValue);
  }

  @override
  void applyNewLine() {
    if (readOnly) return;
    super.applyNewLine();
  }

  @override
  void applyIndent() {
    if (readOnly) return;
    super.applyIndent();
  }

  @override
  void applyOutdent() {
    if (readOnly) return;
    super.applyOutdent();
  }

  @override
  void deleteBackward() {
    if (readOnly) return;
    super.deleteBackward();
  }

  @override
  void deleteForward() {
    if (readOnly) return;
    super.deleteForward();
  }

  @override
  void deleteWordBackward() {
    if (readOnly) return;
    super.deleteWordBackward();
  }

  @override
  void deleteWordForward() {
    if (readOnly) return;
    super.deleteWordForward();
  }

  @override
  void deleteLineBackward() {
    if (readOnly) return;
    super.deleteLineBackward();
  }

  @override
  void deleteLineForward() {
    if (readOnly) return;
    super.deleteLineForward();
  }

  @override
  void deleteSelection() {
    if (readOnly) return;
    super.deleteSelection();
  }

  @override
  void deleteSelectionLines([bool keepExtentOffset = true]) {
    if (readOnly) return;
    super.deleteSelectionLines(keepExtentOffset);
  }

  @override
  void moveSelectionLinesUp() {
    if (readOnly) return;
    super.moveSelectionLinesUp();
  }

  @override
  void moveSelectionLinesDown() {
    if (readOnly) return;
    super.moveSelectionLinesDown();
  }

  @override
  void transposeCharacters() {
    if (readOnly) return;
    super.transposeCharacters();
  }

  @override
  void cut() {
    if (readOnly) return;
    super.cut();
  }

  @override
  void paste() {
    if (readOnly) return;
    super.paste();
  }

  @override
  void undo() {
    if (readOnly) return;
    super.undo();
  }

  @override
  void redo() {
    if (readOnly) return;
    super.redo();
  }

  @override
  void replaceSelection(String replacement, [CodeLineSelection? selection]) {
    if (readOnly) return;
    super.replaceSelection(replacement, selection);
  }

  @override
  void replaceAll(Pattern pattern, String replacement) {
    if (readOnly) return;
    super.replaceAll(pattern, replacement);
  }

  @override
  void runRevocableOp(VoidCallback op) {
    if (readOnly) return;
    super.runRevocableOp(op);
  }
}

class _MobileToggleCommentIntent extends Intent {
  const _MobileToggleCommentIntent();
}

class _MobileIndentIntent extends Intent {
  const _MobileIndentIntent();
}

class _MobileOutdentIntent extends Intent {
  const _MobileOutdentIntent();
}

class _MobileUndoIntent extends Intent {
  const _MobileUndoIntent();
}

class _MobileRedoIntent extends Intent {
  const _MobileRedoIntent();
}

class _FocusedEditorAction<T extends Intent> extends Action<T> {
  _FocusedEditorAction({
    required this.isEnabledCheck,
    required this.onInvokeCallback,
  });

  final bool Function() isEnabledCheck;
  final VoidCallback onInvokeCallback;

  @override
  bool isEnabled(T intent) => isEnabledCheck();

  @override
  Object? invoke(T intent) {
    onInvokeCallback();
    return null;
  }
}
