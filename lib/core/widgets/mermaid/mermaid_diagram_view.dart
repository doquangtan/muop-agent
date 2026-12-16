import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/mermaid/mermaid_parser.dart';

/// Thẻ hiển thị khối Mermaid trong Markdown & Chat:
/// - Tự động phân tích cú pháp Mermaid và vẽ sơ đồ trực quan (Flowchart, State, Sequence, Class, ER, Pie)
/// - Cho phép chuyển nhanh giữa chế độ "Sơ đồ" và "Mã nguồn"
/// - Hỗ trợ mở toàn màn hình với pan/zoom (InteractiveViewer) và sao chép mã nguồn
class MermaidBlockCard extends StatefulWidget {
  const MermaidBlockCard({
    super.key,
    required this.code,
    this.isMobile = false,
  });

  final String code;
  final bool isMobile;

  @override
  State<MermaidBlockCard> createState() => _MermaidBlockCardState();
}

class _MermaidBlockCardState extends State<MermaidBlockCard> {
  late MermaidDiagram _diagram;
  bool _showSource = false;

  @override
  void initState() {
    super.initState();
    _diagram = MermaidParser.parse(widget.code);
  }

  @override
  void didUpdateWidget(covariant MermaidBlockCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.code != widget.code) {
      _diagram = MermaidParser.parse(widget.code);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final canRenderGraph = _diagram.hasRenderableContent;
    final showingGraph = canRenderGraph && !_showSource;
    final lineCount = widget.code.split('\n').length;

    final statsText = _buildStatsText(lineCount);

    return Container(
      key: const Key('mermaid-workflow-card'),
      margin: const EdgeInsets.symmetric(vertical: 8),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: scheme.tertiary.withAlpha(120),
          width: 1,
        ),
        boxShadow: const [
          BoxShadow(
            color: Color(0x33000000),
            blurRadius: 4,
            offset: Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          // Header bar
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: scheme.tertiary.withAlpha(40),
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(9),
              ),
              border: Border(
                bottom: BorderSide(
                  color: scheme.tertiary.withAlpha(80),
                  width: 0.8,
                ),
              ),
            ),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 6,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.account_tree_outlined,
                      size: 14,
                      color: scheme.tertiary,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      'MERMAID WORKFLOW GRAPH',
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        color: scheme.tertiary,
                        letterSpacing: 0.6,
                      ),
                    ),
                    if (_diagram.headerLabel != 'MERMAID') ...[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 1.5,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.tertiary.withAlpha(35),
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(
                            color: scheme.tertiary.withAlpha(90),
                            width: 0.7,
                          ),
                        ),
                        child: Text(
                          _diagram.headerLabel,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 9.5,
                            fontWeight: FontWeight.w700,
                            color: scheme.tertiary,
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(width: 6),
                    Text(
                      statsText,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 10,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (canRenderGraph) ...[
                      _HeaderModeChip(
                        label: 'Sơ đồ',
                        icon: Icons.schema_outlined,
                        selected: !_showSource,
                        onTap: () => setState(() => _showSource = false),
                      ),
                      const SizedBox(width: 4),
                      _HeaderModeChip(
                        label: 'Mã nguồn',
                        icon: Icons.code_rounded,
                        selected: _showSource,
                        onTap: () => setState(() => _showSource = true),
                      ),
                      const SizedBox(width: 4),
                      _HeaderIconButton(
                        tooltip: 'Mở rộng sơ đồ',
                        icon: Icons.open_in_full_rounded,
                        onTap: () => _openFullscreenViewer(context),
                      ),
                      const SizedBox(width: 2),
                    ],
                    InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: () {
                        Clipboard.setData(ClipboardData(text: widget.code));
                        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                          const SnackBar(
                            content: Text('Đã sao chép mã Mermaid!'),
                            duration: Duration(seconds: 2),
                            behavior: SnackBarBehavior.floating,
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
                              size: 13,
                              color: scheme.onSurfaceVariant,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              'Sao chép',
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
              ],
            ),
          ),

          // Title bar (nếu trong Mermaid có khai báo title)
          if (_diagram.title.isNotEmpty)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerLow,
                border: Border(
                  bottom: BorderSide(color: scheme.outlineVariant, width: 0.6),
                ),
              ),
              child: Text(
                _diagram.title,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: scheme.onSurface,
                ),
              ),
            ),

          // Body: Sơ đồ trực quan hoặc mã nguồn
          if (showingGraph)
            SelectionContainer.disabled(
              child: _InlineDiagramViewport(
                diagram: _diagram,
                scheme: scheme,
                status: status,
                isMobile: widget.isMobile,
              ),
            )
          else ...[
            if (!canRenderGraph)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: status.warning.withAlpha(24),
                  border: Border(
                    bottom: BorderSide(
                      color: status.warning.withAlpha(70),
                      width: 0.7,
                    ),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.info_outline_rounded,
                      size: 14,
                      color: status.warning,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        _diagram.unsupportedKeyword.isNotEmpty
                            ? 'Chưa hỗ trợ vẽ dạng "${_diagram.unsupportedKeyword}" — đang hiển thị mã nguồn'
                            : 'Chưa đủ cú pháp để dựng sơ đồ — đang hiển thị mã nguồn',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: status.warning,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.all(12),
              child: SelectableText(
                widget.code,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12.0,
                  height: 1.48,
                  color: scheme.onSurface,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  String _buildStatsText(int lineCount) {
    if (_diagram.isSupportedGraph && _diagram.nodes.isNotEmpty) {
      return '(${_diagram.nodes.length} nút · ${_diagram.edges.length} nhánh)';
    }
    if (_diagram.type == MermaidDiagramType.sequence &&
        _diagram.participants.isNotEmpty) {
      return '(${_diagram.participants.length} đối tượng · ${_diagram.sequenceItems.length} bước)';
    }
    if (_diagram.type == MermaidDiagramType.pie &&
        _diagram.pieSlices.isNotEmpty) {
      return '(${_diagram.pieSlices.length} phần)';
    }
    return '($lineCount dòng)';
  }

  void _openFullscreenViewer(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (dialogCtx) => _MermaidFullscreenDialog(
        code: widget.code,
        diagram: _diagram,
      ),
    );
  }
}

class _HeaderModeChip extends StatelessWidget {
  const _HeaderModeChip({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
        decoration: BoxDecoration(
          color: selected
              ? scheme.tertiary.withAlpha(55)
              : scheme.surfaceContainerHigh.withAlpha(120),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: selected
                ? scheme.tertiary.withAlpha(180)
                : scheme.outlineVariant,
            width: 0.8,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 12,
              color: selected ? scheme.tertiary : scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                color: selected ? scheme.tertiary : scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HeaderIconButton extends StatelessWidget {
  const _HeaderIconButton({
    required this.tooltip,
    required this.icon,
    required this.onTap,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(4),
          child: Icon(icon, size: 14, color: scheme.onSurfaceVariant),
        ),
      ),
    );
  }
}

class _InlineDiagramViewport extends StatelessWidget {
  const _InlineDiagramViewport({
    required this.diagram,
    required this.scheme,
    required this.status,
    required this.isMobile,
  });

  final MermaidDiagram diagram;
  final ColorScheme scheme;
  final AppStatusColors status;
  final bool isMobile;

  @override
  Widget build(BuildContext context) {
    final textDirection = Directionality.of(context);
    final widgetCanvas = MermaidDiagramCanvas(
      diagram: diagram,
      scheme: scheme,
      status: status,
      textDirection: textDirection,
    );

    if (diagram.type == MermaidDiagramType.pie) {
      return Padding(
        padding: const EdgeInsets.all(14),
        child: widgetCanvas,
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : (isMobile ? 320.0 : 640.0);
        final naturalSize = widgetCanvas.computeNaturalSize();

        // Nếu sơ đồ vừa hoặc hơi rộng một chút (<= 1.25x), thu gọn nhẹ để vừa khung
        final double scale = naturalSize.width > maxWidth &&
                naturalSize.width <= maxWidth * 1.25
            ? (maxWidth / naturalSize.width)
            : 1.0;

        final scaledWidth = naturalSize.width * scale;
        final scaledHeight = naturalSize.height * scale;

        Widget content;
        if (scaledWidth > maxWidth) {
          content = SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SizedBox(
              width: scaledWidth,
              height: scaledHeight,
              child: FittedBox(
                fit: BoxFit.contain,
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: naturalSize.width,
                  height: naturalSize.height,
                  child: widgetCanvas,
                ),
              ),
            ),
          );
        } else {
          content = SizedBox(
            width: maxWidth,
            height: scaledHeight,
            child: Center(
              child: SizedBox(
                width: scaledWidth,
                height: scaledHeight,
                child: FittedBox(
                  fit: BoxFit.contain,
                  child: SizedBox(
                    width: naturalSize.width,
                    height: naturalSize.height,
                    child: widgetCanvas,
                  ),
                ),
              ),
            ),
          );
        }

        const double maxInlineHeight = 520.0;
        if (scaledHeight > maxInlineHeight) {
          content = SizedBox(
            height: maxInlineHeight,
            child: SingleChildScrollView(
              child: content,
            ),
          );
        }

        return ClipRRect(
          borderRadius: const BorderRadius.vertical(bottom: Radius.circular(9)),
          child: content,
        );
      },
    );
  }
}

class _MermaidFullscreenDialog extends StatefulWidget {
  const _MermaidFullscreenDialog({
    required this.code,
    required this.diagram,
  });

  final String code;
  final MermaidDiagram diagram;

  @override
  State<_MermaidFullscreenDialog> createState() =>
      _MermaidFullscreenDialogState();
}

class _MermaidFullscreenDialogState extends State<_MermaidFullscreenDialog> {
  final TransformationController _transformController =
      TransformationController();
  bool _showSource = false;

  @override
  void dispose() {
    _transformController.dispose();
    super.dispose();
  }

  void _zoomBy(double factor) {
    final current = _transformController.value.clone();
    final currentScale = current.getMaxScaleOnAxis();
    final targetScale = (currentScale * factor).clamp(0.25, 4.0);
    final applied = targetScale / currentScale;
    current.scaleByDouble(applied, applied, applied, 1.0);
    _transformController.value = current;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final textDirection = Directionality.of(context);
    final canvas = MermaidDiagramCanvas(
      diagram: widget.diagram,
      scheme: scheme,
      status: status,
      textDirection: textDirection,
    );
    final size = canvas.computeNaturalSize();

    return Dialog(
      insetPadding: const EdgeInsets.all(20),
      backgroundColor: scheme.surfaceContainerLowest,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: scheme.outlineVariant, width: 1),
      ),
      child: SizedBox(
        width: math.min(MediaQuery.sizeOf(context).width - 40, 1120),
        height: math.min(MediaQuery.sizeOf(context).height - 40, 780),
        child: Column(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerLow,
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(13),
                ),
                border: Border(
                  bottom: BorderSide(color: scheme.outlineVariant, width: 0.8),
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.account_tree_outlined,
                    size: 16,
                    color: scheme.tertiary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      widget.diagram.title.isNotEmpty
                          ? widget.diagram.title
                          : 'MERMAID WORKFLOW GRAPH · ${widget.diagram.headerLabel}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                  _HeaderModeChip(
                    label: 'Sơ đồ',
                    icon: Icons.schema_outlined,
                    selected: !_showSource,
                    onTap: () => setState(() => _showSource = false),
                  ),
                  const SizedBox(width: 6),
                  _HeaderModeChip(
                    label: 'Mã nguồn',
                    icon: Icons.code_rounded,
                    selected: _showSource,
                    onTap: () => setState(() => _showSource = true),
                  ),
                  if (!_showSource &&
                      widget.diagram.type != MermaidDiagramType.pie) ...[
                    const SizedBox(width: 8),
                    IconButton(
                      tooltip: 'Thu nhỏ',
                      visualDensity: VisualDensity.compact,
                      onPressed: () => _zoomBy(0.8),
                      icon: const Icon(Icons.zoom_out_rounded, size: 18),
                    ),
                    IconButton(
                      tooltip: 'Đặt lại tỷ lệ 100%',
                      visualDensity: VisualDensity.compact,
                      onPressed: () =>
                          _transformController.value = Matrix4.identity(),
                      icon: const Icon(Icons.center_focus_strong_rounded, size: 17),
                    ),
                    IconButton(
                      tooltip: 'Phóng to',
                      visualDensity: VisualDensity.compact,
                      onPressed: () => _zoomBy(1.25),
                      icon: const Icon(Icons.zoom_in_rounded, size: 18),
                    ),
                  ],
                  IconButton(
                    tooltip: 'Đóng',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded, size: 18),
                  ),
                ],
              ),
            ),
            Expanded(
              child: _showSource
                  ? SingleChildScrollView(
                      padding: const EdgeInsets.all(16),
                      child: SelectableText(
                        widget.code,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 13,
                          height: 1.5,
                          color: scheme.onSurface,
                        ),
                      ),
                    )
                  : widget.diagram.type == MermaidDiagramType.pie
                      ? Center(
                          child: SingleChildScrollView(
                            padding: const EdgeInsets.all(24),
                            child: canvas,
                          ),
                        )
                      : InteractiveViewer(
                          transformationController: _transformController,
                          constrained: false,
                          boundaryMargin: const EdgeInsets.all(160),
                          minScale: 0.25,
                          maxScale: 4.0,
                          child: SizedBox(
                            width: size.width,
                            height: size.height,
                            child: canvas,
                          ),
                        ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Widget vẽ sơ đồ Mermaid trực tiếp bằng Flutter Canvas (hỗ trợ cả Light & Dark).
class MermaidDiagramCanvas extends StatelessWidget {
  const MermaidDiagramCanvas({
    super.key,
    required this.diagram,
    required this.scheme,
    required this.status,
    required this.textDirection,
  });

  final MermaidDiagram diagram;
  final ColorScheme scheme;
  final AppStatusColors status;
  final TextDirection textDirection;

  static const TextStyle _nodeTextStyle = TextStyle(
    fontSize: 12.5,
    fontWeight: FontWeight.w600,
    height: 1.32,
  );

  static const TextStyle _edgeLabelStyle = TextStyle(
    fontSize: 10.5,
    fontWeight: FontWeight.w600,
    height: 1.25,
  );

  ({double width, double height}) _measureNode(MermaidNode node) {
    if (node.shape == MermaidNodeShape.stateStart ||
        node.shape == MermaidNodeShape.stateEnd) {
      return (width: 26.0, height: 26.0);
    }

    final displayLabel = node.label.isEmpty ? node.id : node.label;
    final painter = TextPainter(
      text: TextSpan(
        text: displayLabel,
        style: _nodeTextStyle,
      ),
      textAlign: TextAlign.center,
      textDirection: textDirection,
    )..layout(maxWidth: 220);

    final textW = painter.width;
    final textH = painter.height;

    switch (node.shape) {
      case MermaidNodeShape.diamond:
        final w = math.max(96.0, textW * 1.45 + 36.0);
        final h = math.max(60.0, textH * 1.45 + 30.0);
        return (width: w, height: h);
      case MermaidNodeShape.circle:
      case MermaidNodeShape.doubleCircle:
        final d = math.max(58.0, math.max(textW, textH) + 28.0);
        return (width: d, height: d);
      case MermaidNodeShape.database:
        return (
          width: math.max(90.0, textW + 30.0),
          height: math.max(52.0, textH + 28.0),
        );
      case MermaidNodeShape.hexagon:
      case MermaidNodeShape.parallelogram:
        return (
          width: math.max(94.0, textW + 42.0),
          height: math.max(40.0, textH + 20.0),
        );
      case MermaidNodeShape.stadium:
      case MermaidNodeShape.subroutine:
      case MermaidNodeShape.rounded:
      case MermaidNodeShape.rect:
        return (
          width: math.max(84.0, textW + 28.0),
          height: math.max(38.0, textH + 20.0),
        );
      case MermaidNodeShape.stateStart:
      case MermaidNodeShape.stateEnd:
        return (width: 26.0, height: 26.0);
    }
  }

  _SequenceLayout _computeSequenceLayout() {
    const double outerPad = 20.0;
    const double colGap = 24.0;
    const double headerHeight = 42.0;
    const double rowStep = 48.0;

    final colWidths = <double>[];
    for (final p in diagram.participants) {
      final tp = TextPainter(
        text: TextSpan(text: p.label, style: _nodeTextStyle),
        textDirection: textDirection,
      )..layout(maxWidth: 160);
      colWidths.add(math.max(96.0, tp.width + 26.0));
    }

    final colCenters = <double>[];
    double xCursor = outerPad;
    for (int i = 0; i < colWidths.length; i++) {
      colCenters.add(xCursor + colWidths[i] / 2);
      xCursor += colWidths[i] + colGap;
    }

    final totalWidth = math.max(
      240.0,
      xCursor - colGap + outerPad,
    );

    double yCursor = outerPad + headerHeight + 24.0;
    final itemTops = <double>[];
    for (final item in diagram.sequenceItems) {
      itemTops.add(yCursor);
      switch (item.kind) {
        case MermaidSequenceItemKind.message:
          yCursor += item.fromId == item.toId ? 54.0 : rowStep;
          break;
        case MermaidSequenceItemKind.note:
          yCursor += 44.0;
          break;
        case MermaidSequenceItemKind.blockStart:
        case MermaidSequenceItemKind.blockElse:
          yCursor += 30.0;
          break;
        case MermaidSequenceItemKind.blockEnd:
          yCursor += 18.0;
          break;
      }
    }

    final bottomCardsTop = yCursor + 10.0;
    final totalHeight = bottomCardsTop + headerHeight + outerPad;

    return _SequenceLayout(
      width: totalWidth,
      height: totalHeight,
      headerHeight: headerHeight,
      bottomCardsTop: bottomCardsTop,
      colWidths: colWidths,
      colCenters: colCenters,
      itemTops: itemTops,
    );
  }

  Size computeNaturalSize() {
    if (diagram.isSupportedGraph) {
      final layout = MermaidLayoutEngine.computeGraphLayout(
        diagram,
        measureNode: _measureNode,
      );
      return Size(layout.width, layout.height);
    }
    if (diagram.type == MermaidDiagramType.sequence) {
      final seq = _computeSequenceLayout();
      return Size(seq.width, seq.height);
    }
    if (diagram.type == MermaidDiagramType.pie) {
      return Size(360, math.max(180, diagram.pieSlices.length * 28.0 + 40.0));
    }
    return const Size(240, 120);
  }

  @override
  Widget build(BuildContext context) {
    if (diagram.type == MermaidDiagramType.pie) {
      return _PieChartView(
        slices: diagram.pieSlices,
        showData: diagram.pieShowData,
        scheme: scheme,
        status: status,
      );
    }

    if (diagram.type == MermaidDiagramType.sequence) {
      final seqLayout = _computeSequenceLayout();
      return CustomPaint(
        size: Size(seqLayout.width, seqLayout.height),
        painter: _SequencePainter(
          diagram: diagram,
          layout: seqLayout,
          scheme: scheme,
          status: status,
          textDirection: textDirection,
          nodeTextStyle: _nodeTextStyle,
          edgeLabelStyle: _edgeLabelStyle,
        ),
      );
    }

    final graphLayout = MermaidLayoutEngine.computeGraphLayout(
      diagram,
      measureNode: _measureNode,
    );
    return CustomPaint(
      size: Size(graphLayout.width, graphLayout.height),
      painter: _FlowGraphPainter(
        diagram: diagram,
        layout: graphLayout,
        scheme: scheme,
        status: status,
        textDirection: textDirection,
        nodeTextStyle: _nodeTextStyle,
        edgeLabelStyle: _edgeLabelStyle,
      ),
    );
  }
}

class _FlowGraphPainter extends CustomPainter {
  const _FlowGraphPainter({
    required this.diagram,
    required this.layout,
    required this.scheme,
    required this.status,
    required this.textDirection,
    required this.nodeTextStyle,
    required this.edgeLabelStyle,
  });

  final MermaidDiagram diagram;
  final MermaidGraphLayout layout;
  final ColorScheme scheme;
  final AppStatusColors status;
  final TextDirection textDirection;
  final TextStyle nodeTextStyle;
  final TextStyle edgeLabelStyle;

  @override
  void paint(Canvas canvas, Size size) {
    // 1. Vẽ lưới chấm nền nhẹ (Apple Canvas aesthetic)
    final dotPaint = Paint()
      ..color = scheme.outlineVariant.withAlpha(75)
      ..style = PaintingStyle.fill;
    const double gridStep = 20.0;
    for (double x = 14; x < size.width; x += gridStep) {
      for (double y = 14; y < size.height; y += gridStep) {
        canvas.drawCircle(Offset(x, y), 0.9, dotPaint);
      }
    }

    // 2. Vẽ các khung Subgraph (từ ngoài vào trong)
    for (final sgBox in layout.subgraphBoxes) {
      final rrect = RRect.fromRectAndRadius(
        Rect.fromLTWH(sgBox.x, sgBox.y, sgBox.width, sgBox.height),
        const Radius.circular(10),
      );
      canvas.drawRRect(
        rrect,
        Paint()
          ..color = scheme.surfaceContainerLow.withAlpha(175)
          ..style = PaintingStyle.fill,
      );
      _drawDashedRRect(
        canvas,
        rrect,
        Paint()
          ..color = scheme.outline.withAlpha(140)
          ..strokeWidth = 1.1
          ..style = PaintingStyle.stroke,
      );

      if (sgBox.subgraph.title.isNotEmpty) {
        final tp = TextPainter(
          text: TextSpan(
            text: sgBox.subgraph.title,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: scheme.primary,
            ),
          ),
          textDirection: textDirection,
        )..layout(maxWidth: math.max(60, sgBox.width - 20));
        final pillRect = RRect.fromRectAndRadius(
          Rect.fromLTWH(sgBox.x + 10, sgBox.y + 6, tp.width + 12, tp.height + 5),
          const Radius.circular(5),
        );
        canvas.drawRRect(
          pillRect,
          Paint()..color = scheme.surfaceContainerHigh,
        );
        tp.paint(canvas, Offset(sgBox.x + 16, sgBox.y + 8.5));
      }
    }

    // 3. Vẽ đường nối (Edges) trước, nhãn cạnh vẽ sau khi đường xong để không bị đè
    final pendingEdgeLabels = <({Offset pos, String label, bool isBack})>[];
    for (final route in layout.edgeRoutes) {
      if (route.edge.style == MermaidEdgeStyle.invisible) continue;
      final fromBox = layout.nodeBoxes[route.edge.from];
      final toBox = layout.nodeBoxes[route.edge.to];
      if (fromBox == null || toBox == null) continue;

      final labelPos = _paintEdge(canvas, route, fromBox, toBox);
      if (route.edge.label.isNotEmpty && labelPos != null) {
        pendingEdgeLabels.add((
          pos: labelPos,
          label: route.edge.label,
          isBack: route.isBackEdge,
        ));
      }
    }

    // 4. Vẽ các nút (Nodes)
    for (final box in layout.nodeBoxes.values) {
      _paintNode(canvas, box);
    }

    // 5. Vẽ nhãn cạnh lên trên cùng (với nền đục nhẹ để luôn dễ đọc)
    for (final item in pendingEdgeLabels) {
      _paintEdgeLabel(canvas, item.pos, item.label, isBack: item.isBack);
    }
  }

  Offset? _paintEdge(
    Canvas canvas,
    MermaidEdgeRoute route,
    MermaidNodeBox from,
    MermaidNodeBox to,
  ) {
    final edge = route.edge;
    final Color strokeColor = route.isBackEdge
        ? scheme.tertiary.withAlpha(210)
        : scheme.onSurfaceVariant.withAlpha(200);
    final double strokeWidth = edge.style == MermaidEdgeStyle.thick ? 2.5 : 1.5;

    final paint = Paint()
      ..color = strokeColor
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final path = Path();
    Offset start;
    Offset end;
    Offset ctrl1;
    Offset ctrl2;
    Offset labelCenter;

    if (route.isSelfLoop) {
      start = Offset(from.right, from.centerY - 6);
      end = Offset(from.right, from.centerY + 6);
      ctrl1 = Offset(from.right + 44, from.centerY - 34);
      ctrl2 = Offset(from.right + 44, from.centerY + 34);
      path.moveTo(start.dx, start.dy);
      path.cubicTo(ctrl1.dx, ctrl1.dy, ctrl2.dx, ctrl2.dy, end.dx, end.dy);
      labelCenter = Offset(from.right + 34, from.centerY);
    } else {
      final isHorizontal = diagram.direction.isHorizontal;
      final double spreadOffset = route.parallelCount > 1
          ? (route.parallelIndex - (route.parallelCount - 1) / 2) * 20.0
          : 0.0;

      if (route.isBackEdge) {
        if (isHorizontal) {
          start = Offset(from.centerX, from.y);
          end = Offset(to.centerX, to.y);
          final arcTop = math.min(from.y, to.y) - 42.0 - spreadOffset.abs();
          ctrl1 = Offset(start.dx, arcTop);
          ctrl2 = Offset(end.dx, arcTop);
          path.moveTo(start.dx, start.dy);
          path.cubicTo(ctrl1.dx, ctrl1.dy, ctrl2.dx, ctrl2.dy, end.dx, end.dy);
          labelCenter = _cubicPoint(start, ctrl1, ctrl2, end, 0.5);
        } else {
          start = Offset(from.right, from.centerY);
          end = Offset(to.right, to.centerY);
          final arcRight = math.max(from.right, to.right) + 46.0 + spreadOffset.abs();
          ctrl1 = Offset(arcRight, start.dy);
          ctrl2 = Offset(arcRight, end.dy);
          path.moveTo(start.dx, start.dy);
          path.cubicTo(ctrl1.dx, ctrl1.dy, ctrl2.dx, ctrl2.dy, end.dx, end.dy);
          labelCenter = _cubicPoint(start, ctrl1, ctrl2, end, 0.5);
        }
      } else if (isHorizontal) {
        final forward = to.centerX >= from.centerX;
        start = Offset(forward ? from.right : from.x, from.centerY);
        end = Offset(forward ? to.x : to.right, to.centerY);
        final midX = (start.dx + end.dx) / 2;
        ctrl1 = Offset(midX, start.dy + spreadOffset);
        ctrl2 = Offset(midX, end.dy + spreadOffset);
        path.moveTo(start.dx, start.dy);
        path.cubicTo(ctrl1.dx, ctrl1.dy, ctrl2.dx, ctrl2.dy, end.dx, end.dy);
        labelCenter = _cubicPoint(start, ctrl1, ctrl2, end, 0.5);
      } else {
        final forward = to.centerY >= from.centerY;
        start = Offset(from.centerX, forward ? from.bottom : from.y);
        end = Offset(to.centerX, forward ? to.y : to.bottom);
        final midY = (start.dy + end.dy) / 2;
        ctrl1 = Offset(start.dx + spreadOffset, midY);
        ctrl2 = Offset(end.dx + spreadOffset, midY);
        path.moveTo(start.dx, start.dy);
        path.cubicTo(ctrl1.dx, ctrl1.dy, ctrl2.dx, ctrl2.dy, end.dx, end.dy);
        labelCenter = _cubicPoint(start, ctrl1, ctrl2, end, 0.5);
      }
    }

    if (edge.style == MermaidEdgeStyle.dashed) {
      _drawDashedPath(canvas, path, paint);
    } else {
      canvas.drawPath(path, paint);
    }

    if (edge.hasArrowEnd) {
      final tangent = _cubicTangentAtEnd(start, ctrl1, ctrl2, end);
      _drawArrowhead(canvas, end, tangent, strokeColor, size: 7.5);
    }
    if (edge.hasArrowStart) {
      final tangent = _cubicTangentAtStart(start, ctrl1, ctrl2, end);
      _drawArrowhead(canvas, start, -tangent, strokeColor, size: 7.5);
    }

    return labelCenter;
  }

  void _paintEdgeLabel(
    Canvas canvas,
    Offset center,
    String label, {
    required bool isBack,
  }) {
    final tp = TextPainter(
      text: TextSpan(
        text: label,
        style: edgeLabelStyle.copyWith(
          color: isBack ? scheme.tertiary : scheme.onSurface,
        ),
      ),
      textAlign: TextAlign.center,
      textDirection: textDirection,
    )..layout(maxWidth: 160);

    final rect = Rect.fromCenter(
      center: center,
      width: tp.width + 12,
      height: tp.height + 6,
    );
    final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(6));
    canvas.drawRRect(
      rrect,
      Paint()..color = scheme.surfaceContainerLowest.withAlpha(240),
    );
    canvas.drawRRect(
      rrect,
      Paint()
        ..color = (isBack ? scheme.tertiary : scheme.outlineVariant).withAlpha(160)
        ..strokeWidth = 0.8
        ..style = PaintingStyle.stroke,
    );
    tp.paint(
      canvas,
      Offset(rect.left + 6, rect.top + 3),
    );
  }

  void _paintNode(Canvas canvas, MermaidNodeBox box) {
    final node = box.node;
    final rect = Rect.fromLTWH(box.x, box.y, box.width, box.height);

    if (node.shape == MermaidNodeShape.stateStart) {
      canvas.drawCircle(
        rect.center,
        9.5,
        Paint()..color = scheme.primary,
      );
      return;
    }

    if (node.shape == MermaidNodeShape.stateEnd) {
      canvas.drawCircle(
        rect.center,
        11.0,
        Paint()
          ..color = scheme.primary
          ..strokeWidth = 1.8
          ..style = PaintingStyle.stroke,
      );
      canvas.drawCircle(
        rect.center,
        6.5,
        Paint()..color = scheme.primary,
      );
      return;
    }

    final isDecision = node.shape == MermaidNodeShape.diamond;
    final isDb = node.shape == MermaidNodeShape.database;
    final isCircle = node.shape == MermaidNodeShape.circle ||
        node.shape == MermaidNodeShape.doubleCircle;

    final Color fillColor = isDecision
        ? Color.alphaBlend(
            scheme.tertiary.withAlpha(32),
            scheme.surfaceContainerHigh,
          )
        : isDb
            ? Color.alphaBlend(
                scheme.secondary.withAlpha(28),
                scheme.surfaceContainerHigh,
              )
            : isCircle
                ? Color.alphaBlend(
                    scheme.primary.withAlpha(32),
                    scheme.surfaceContainerHigh,
                  )
                : scheme.surfaceContainerHigh;

    final Color borderColor = isDecision
        ? scheme.tertiary.withAlpha(190)
        : isDb
            ? scheme.secondary.withAlpha(180)
            : scheme.primary.withAlpha(165);

    final fillPaint = Paint()
      ..color = fillColor
      ..style = PaintingStyle.fill;
    final borderPaint = Paint()
      ..color = borderColor
      ..strokeWidth = 1.3
      ..style = PaintingStyle.stroke;

    switch (node.shape) {
      case MermaidNodeShape.diamond:
        final p = Path()
          ..moveTo(rect.center.dx, rect.top)
          ..lineTo(rect.right, rect.center.dy)
          ..lineTo(rect.center.dx, rect.bottom)
          ..lineTo(rect.left, rect.center.dy)
          ..close();
        canvas.drawPath(p, fillPaint);
        canvas.drawPath(p, borderPaint);
        break;

      case MermaidNodeShape.circle:
      case MermaidNodeShape.doubleCircle:
        final radius = math.min(rect.width, rect.height) / 2;
        canvas.drawCircle(rect.center, radius, fillPaint);
        canvas.drawCircle(rect.center, radius, borderPaint);
        if (node.shape == MermaidNodeShape.doubleCircle) {
          canvas.drawCircle(rect.center, radius - 4, borderPaint);
        }
        break;

      case MermaidNodeShape.stadium:
        final r = RRect.fromRectAndRadius(
          rect,
          Radius.circular(rect.height / 2),
        );
        canvas.drawRRect(r, fillPaint);
        canvas.drawRRect(r, borderPaint);
        break;

      case MermaidNodeShape.rounded:
        final r = RRect.fromRectAndRadius(rect, const Radius.circular(10));
        canvas.drawRRect(r, fillPaint);
        canvas.drawRRect(r, borderPaint);
        break;

      case MermaidNodeShape.subroutine:
        final r = RRect.fromRectAndRadius(rect, const Radius.circular(6));
        canvas.drawRRect(r, fillPaint);
        canvas.drawRRect(r, borderPaint);
        canvas.drawLine(
          Offset(rect.left + 7, rect.top),
          Offset(rect.left + 7, rect.bottom),
          borderPaint,
        );
        canvas.drawLine(
          Offset(rect.right - 7, rect.top),
          Offset(rect.right - 7, rect.bottom),
          borderPaint,
        );
        break;

      case MermaidNodeShape.database:
        const double capH = 10.0;
        final bodyPath = Path()
          ..moveTo(rect.left, rect.top + capH / 2)
          ..lineTo(rect.left, rect.bottom - capH / 2)
          ..arcToPoint(
            Offset(rect.right, rect.bottom - capH / 2),
            radius: Radius.elliptical(rect.width / 2, capH / 2),
            clockwise: false,
          )
          ..lineTo(rect.right, rect.top + capH / 2)
          ..arcToPoint(
            Offset(rect.left, rect.top + capH / 2),
            radius: Radius.elliptical(rect.width / 2, capH / 2),
            clockwise: false,
          )
          ..close();
        canvas.drawPath(bodyPath, fillPaint);
        canvas.drawPath(bodyPath, borderPaint);
        canvas.drawOval(
          Rect.fromLTWH(rect.left, rect.top, rect.width, capH),
          fillPaint,
        );
        canvas.drawOval(
          Rect.fromLTWH(rect.left, rect.top, rect.width, capH),
          borderPaint,
        );
        break;

      case MermaidNodeShape.hexagon:
        const double inset = 12.0;
        final p = Path()
          ..moveTo(rect.left + inset, rect.top)
          ..lineTo(rect.right - inset, rect.top)
          ..lineTo(rect.right, rect.center.dy)
          ..lineTo(rect.right - inset, rect.bottom)
          ..lineTo(rect.left + inset, rect.bottom)
          ..lineTo(rect.left, rect.center.dy)
          ..close();
        canvas.drawPath(p, fillPaint);
        canvas.drawPath(p, borderPaint);
        break;

      case MermaidNodeShape.parallelogram:
        const double skew = 11.0;
        final p = Path()
          ..moveTo(rect.left + skew, rect.top)
          ..lineTo(rect.right, rect.top)
          ..lineTo(rect.right - skew, rect.bottom)
          ..lineTo(rect.left, rect.bottom)
          ..close();
        canvas.drawPath(p, fillPaint);
        canvas.drawPath(p, borderPaint);
        break;

      case MermaidNodeShape.rect:
      case MermaidNodeShape.stateStart:
      case MermaidNodeShape.stateEnd:
        final r = RRect.fromRectAndRadius(rect, const Radius.circular(6));
        canvas.drawRRect(r, fillPaint);
        canvas.drawRRect(r, borderPaint);
        break;
    }

    final displayLabel = node.label.isEmpty ? node.id : node.label;
    final tp = TextPainter(
      text: TextSpan(
        text: displayLabel,
        style: nodeTextStyle.copyWith(color: scheme.onSurface),
      ),
      textAlign: TextAlign.center,
      textDirection: textDirection,
    )..layout(maxWidth: math.max(40.0, rect.width - 14));

    tp.paint(
      canvas,
      Offset(
        rect.center.dx - tp.width / 2,
        rect.center.dy - tp.height / 2 + (isDb ? 2.0 : 0.0),
      ),
    );
  }

  @override
  bool shouldRepaint(covariant _FlowGraphPainter oldDelegate) =>
      oldDelegate.diagram != diagram ||
      oldDelegate.scheme != scheme ||
      oldDelegate.layout != layout;
}

class _SequenceLayout {
  const _SequenceLayout({
    required this.width,
    required this.height,
    required this.headerHeight,
    required this.bottomCardsTop,
    required this.colWidths,
    required this.colCenters,
    required this.itemTops,
  });

  final double width;
  final double height;
  final double headerHeight;
  final double bottomCardsTop;
  final List<double> colWidths;
  final List<double> colCenters;
  final List<double> itemTops;
}

class _SequencePainter extends CustomPainter {
  const _SequencePainter({
    required this.diagram,
    required this.layout,
    required this.scheme,
    required this.status,
    required this.textDirection,
    required this.nodeTextStyle,
    required this.edgeLabelStyle,
  });

  final MermaidDiagram diagram;
  final _SequenceLayout layout;
  final ColorScheme scheme;
  final AppStatusColors status;
  final TextDirection textDirection;
  final TextStyle nodeTextStyle;
  final TextStyle edgeLabelStyle;

  @override
  void paint(Canvas canvas, Size size) {
    final indexMap = {
      for (int i = 0; i < diagram.participants.length; i++)
        diagram.participants[i].id: i,
    };

    // 1. Vẽ đường sinh mệnh (lifelines)
    const double topCardsY = 20.0;
    final lifelineStartY = topCardsY + layout.headerHeight;
    final lifelineEndY = layout.bottomCardsTop;
    final lifelinePaint = Paint()
      ..color = scheme.outline.withAlpha(130)
      ..strokeWidth = 1.1
      ..style = PaintingStyle.stroke;

    for (final cx in layout.colCenters) {
      final p = Path()
        ..moveTo(cx, lifelineStartY)
        ..lineTo(cx, lifelineEndY);
      _drawDashedPath(canvas, p, lifelinePaint);
    }

    // 2. Vẽ khung block alt/loop/opt
    final blockStack = <({int startIdx, MermaidSequenceItem item})>[];
    final minX = layout.colCenters.isNotEmpty
        ? layout.colCenters.first - layout.colWidths.first / 2
        : 20.0;
    final maxX = layout.colCenters.isNotEmpty
        ? layout.colCenters.last + layout.colWidths.last / 2
        : size.width - 20.0;

    for (int i = 0; i < diagram.sequenceItems.length; i++) {
      final item = diagram.sequenceItems[i];
      if (item.kind == MermaidSequenceItemKind.blockStart) {
        blockStack.add((startIdx: i, item: item));
      } else if (item.kind == MermaidSequenceItemKind.blockElse) {
        final y = layout.itemTops[i] + 8;
        _drawDashedPath(
          canvas,
          Path()
            ..moveTo(minX, y)
            ..lineTo(maxX, y),
          Paint()
            ..color = scheme.tertiary.withAlpha(140)
            ..strokeWidth = 1.0
            ..style = PaintingStyle.stroke,
        );
        if (item.text.isNotEmpty) {
          _drawTinyBadge(canvas, Offset(minX + 8, y + 4), '[${item.text}]');
        }
      } else if (item.kind == MermaidSequenceItemKind.blockEnd &&
          blockStack.isNotEmpty) {
        final open = blockStack.removeLast();
        final topY = layout.itemTops[open.startIdx];
        final botY = layout.itemTops[i] + 10;
        final rect = Rect.fromLTRB(minX, topY, maxX, botY);
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect, const Radius.circular(8)),
          Paint()
            ..color = scheme.tertiary.withAlpha(120)
            ..strokeWidth = 1.1
            ..style = PaintingStyle.stroke,
        );
        final tag = open.item.text.isNotEmpty
            ? '${open.item.blockKind} [${open.item.text}]'
            : open.item.blockKind;
        _drawTinyBadge(canvas, Offset(rect.left + 6, rect.top + 4), tag);
      }
    }

    // 3. Vẽ các mũi tên tin nhắn & ghi chú
    for (int i = 0; i < diagram.sequenceItems.length; i++) {
      final item = diagram.sequenceItems[i];
      final y = layout.itemTops[i] + 22;

      if (item.kind == MermaidSequenceItemKind.note) {
        final fromIdx = indexMap[item.fromId] ?? 0;
        final toIdx = indexMap[item.toId] ?? fromIdx;
        double cx = (layout.colCenters[fromIdx] + layout.colCenters[toIdx]) / 2;
        if (item.notePosition == 'right of') {
          cx = layout.colCenters[fromIdx] + 72;
        } else if (item.notePosition == 'left of') {
          cx = layout.colCenters[fromIdx] - 72;
        }
        final tp = TextPainter(
          text: TextSpan(
            text: item.text,
            style: edgeLabelStyle.copyWith(color: scheme.onSurface),
          ),
          textAlign: TextAlign.center,
          textDirection: textDirection,
        )..layout(maxWidth: 160);
        final boxRect = Rect.fromCenter(
          center: Offset(cx, y),
          width: tp.width + 16,
          height: tp.height + 10,
        );
        final rrect = RRect.fromRectAndRadius(boxRect, const Radius.circular(6));
        canvas.drawRRect(
          rrect,
          Paint()..color = status.warning.withAlpha(32),
        );
        canvas.drawRRect(
          rrect,
          Paint()
            ..color = status.warning.withAlpha(140)
            ..strokeWidth = 0.9
            ..style = PaintingStyle.stroke,
        );
        tp.paint(canvas, Offset(boxRect.left + 8, boxRect.top + 5));
        continue;
      }

      if (item.kind != MermaidSequenceItemKind.message) continue;
      final fromIdx = indexMap[item.fromId];
      final toIdx = indexMap[item.toId];
      if (fromIdx == null || toIdx == null) continue;

      final x1 = layout.colCenters[fromIdx];
      final x2 = layout.colCenters[toIdx];
      final arrowColor = item.crossEnd
          ? scheme.error
          : (item.dashed ? scheme.secondary : scheme.primary);
      final linePaint = Paint()
        ..color = arrowColor
        ..strokeWidth = 1.5
        ..style = PaintingStyle.stroke;

      final labelText = item.number != null
          ? '${item.number}. ${item.text}'
          : item.text;

      if (fromIdx == toIdx) {
        final loopPath = Path()
          ..moveTo(x1, y - 6)
          ..lineTo(x1 + 36, y - 6)
          ..lineTo(x1 + 36, y + 14)
          ..lineTo(x1, y + 14);
        if (item.dashed) {
          _drawDashedPath(canvas, loopPath, linePaint);
        } else {
          canvas.drawPath(loopPath, linePaint);
        }
        _drawArrowhead(canvas, Offset(x1, y + 14), const Offset(-1, 0), arrowColor);
        if (labelText.isNotEmpty) {
          final tp = TextPainter(
            text: TextSpan(
              text: labelText,
              style: edgeLabelStyle.copyWith(color: scheme.onSurface),
            ),
            textDirection: textDirection,
          )..layout(maxWidth: 160);
          tp.paint(canvas, Offset(x1 + 42, y - 4));
        }
      } else {
        final path = Path()
          ..moveTo(x1, y)
          ..lineTo(x2, y);
        if (item.dashed) {
          _drawDashedPath(canvas, path, linePaint);
        } else {
          canvas.drawPath(path, linePaint);
        }
        final dir = x2 > x1 ? const Offset(1, 0) : const Offset(-1, 0);
        if (item.crossEnd) {
          canvas.drawLine(
            Offset(x2 - 5, y - 5),
            Offset(x2 + 5, y + 5),
            linePaint,
          );
          canvas.drawLine(
            Offset(x2 - 5, y + 5),
            Offset(x2 + 5, y - 5),
            linePaint,
          );
        } else {
          _drawArrowhead(canvas, Offset(x2, y), dir, arrowColor);
        }

        if (labelText.isNotEmpty) {
          final midX = (x1 + x2) / 2;
          final tp = TextPainter(
            text: TextSpan(
              text: labelText,
              style: edgeLabelStyle.copyWith(color: scheme.onSurface),
            ),
            textAlign: TextAlign.center,
            textDirection: textDirection,
          )..layout(maxWidth: math.max(80, (x2 - x1).abs() - 16));
          final bgRect = Rect.fromCenter(
            center: Offset(midX, y - tp.height / 2 - 5),
            width: tp.width + 8,
            height: tp.height + 3,
          );
          canvas.drawRRect(
            RRect.fromRectAndRadius(bgRect, const Radius.circular(4)),
            Paint()..color = scheme.surfaceContainerLowest.withAlpha(235),
          );
          tp.paint(canvas, Offset(bgRect.left + 4, bgRect.top + 1.5));
        }
      }
    }

    // 4. Vẽ thẻ participant ở đầu và cuối
    for (int i = 0; i < diagram.participants.length; i++) {
      final p = diagram.participants[i];
      final w = layout.colWidths[i];
      final cx = layout.colCenters[i];
      for (final top in [topCardsY, layout.bottomCardsTop]) {
        final rect = Rect.fromLTWH(cx - w / 2, top, w, layout.headerHeight);
        final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(8));
        canvas.drawRRect(
          rrect,
          Paint()..color = scheme.surfaceContainerHigh,
        );
        canvas.drawRRect(
          rrect,
          Paint()
            ..color = scheme.primary.withAlpha(165)
            ..strokeWidth = 1.2
            ..style = PaintingStyle.stroke,
        );
        final tp = TextPainter(
          text: TextSpan(
            text: p.label,
            style: nodeTextStyle.copyWith(color: scheme.onSurface),
          ),
          textAlign: TextAlign.center,
          textDirection: textDirection,
        )..layout(maxWidth: w - 12);
        tp.paint(
          canvas,
          Offset(rect.center.dx - tp.width / 2, rect.center.dy - tp.height / 2),
        );
      }
    }
  }

  void _drawTinyBadge(Canvas canvas, Offset topLeft, String text) {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w800,
          color: scheme.tertiary,
        ),
      ),
      textDirection: textDirection,
    )..layout(maxWidth: 220);
    final rect = RRect.fromRectAndRadius(
      Rect.fromLTWH(topLeft.dx, topLeft.dy, tp.width + 10, tp.height + 4),
      const Radius.circular(4),
    );
    canvas.drawRRect(rect, Paint()..color = scheme.tertiary.withAlpha(35));
    tp.paint(canvas, Offset(topLeft.dx + 5, topLeft.dy + 2));
  }

  @override
  bool shouldRepaint(covariant _SequencePainter oldDelegate) =>
      oldDelegate.diagram != diagram || oldDelegate.scheme != scheme;
}

class _PieChartView extends StatelessWidget {
  const _PieChartView({
    required this.slices,
    required this.showData,
    required this.scheme,
    required this.status,
  });

  final List<MermaidPieSlice> slices;
  final bool showData;
  final ColorScheme scheme;
  final AppStatusColors status;

  @override
  Widget build(BuildContext context) {
    final total = slices.fold<double>(0, (s, e) => s + e.value);
    final palette = [
      scheme.primary,
      scheme.tertiary,
      status.success,
      status.warning,
      scheme.secondary,
      scheme.error,
    ];

    return Wrap(
      spacing: 20,
      runSpacing: 16,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        SizedBox(
          width: 140,
          height: 140,
          child: CustomPaint(
            painter: _PiePainter(
              slices: slices,
              total: total,
              palette: palette,
              bgColor: scheme.surfaceContainerLowest,
            ),
          ),
        ),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 260),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (int i = 0; i < slices.length; i++) ...[
                if (i > 0) const SizedBox(height: 6),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 10,
                      height: 10,
                      decoration: BoxDecoration(
                        color: palette[i % palette.length],
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        slices[i].label,
                        style: TextStyle(
                          fontSize: 12.5,
                          color: scheme.onSurface,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      total > 0
                          ? (showData
                              ? '${slices[i].value.toStringAsFixed(slices[i].value == slices[i].value.roundToDouble() ? 0 : 1)} (${((slices[i].value / total) * 100).toStringAsFixed(1)}%)'
                              : '${((slices[i].value / total) * 100).toStringAsFixed(1)}%')
                          : '0%',
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _PiePainter extends CustomPainter {
  const _PiePainter({
    required this.slices,
    required this.total,
    required this.palette,
    required this.bgColor,
  });

  final List<MermaidPieSlice> slices;
  final double total;
  final List<Color> palette;
  final Color bgColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (total <= 0) return;
    final rect = Offset.zero & size;
    double startAngle = -math.pi / 2;
    for (int i = 0; i < slices.length; i++) {
      final sweep = (slices[i].value / total) * math.pi * 2;
      canvas.drawArc(
        rect.deflate(4),
        startAngle,
        sweep,
        true,
        Paint()..color = palette[i % palette.length],
      );
      startAngle += sweep;
    }
    canvas.drawCircle(
      size.center(Offset.zero),
      size.width * 0.24,
      Paint()..color = bgColor,
    );
  }

  @override
  bool shouldRepaint(covariant _PiePainter oldDelegate) =>
      oldDelegate.slices != slices || oldDelegate.total != total;
}

// ---------------- Canvas Path Helpers ----------------

Offset _cubicPoint(Offset p0, Offset p1, Offset p2, Offset p3, double t) {
  final u = 1.0 - t;
  return p0 * (u * u * u) +
      p1 * (3 * u * u * t) +
      p2 * (3 * u * t * t) +
      p3 * (t * t * t);
}

Offset _cubicTangentAtEnd(Offset p0, Offset p1, Offset p2, Offset p3) {
  final d = p3 - p2;
  if (d.distanceSquared > 0.001) return d / d.distance;
  final d2 = p3 - p1;
  if (d2.distanceSquared > 0.001) return d2 / d2.distance;
  final d3 = p3 - p0;
  return d3.distanceSquared > 0.001 ? d3 / d3.distance : const Offset(0, 1);
}

Offset _cubicTangentAtStart(Offset p0, Offset p1, Offset p2, Offset p3) {
  final d = p1 - p0;
  if (d.distanceSquared > 0.001) return d / d.distance;
  final d2 = p2 - p0;
  if (d2.distanceSquared > 0.001) return d2 / d2.distance;
  final d3 = p3 - p0;
  return d3.distanceSquared > 0.001 ? d3 / d3.distance : const Offset(0, 1);
}

void _drawArrowhead(
  Canvas canvas,
  Offset tip,
  Offset dir,
  Color color, {
  double size = 7.5,
}) {
  final angle = math.atan2(dir.dy, dir.dx);
  const double spread = 0.45;
  final p1 = Offset(
    tip.dx - size * math.cos(angle - spread),
    tip.dy - size * math.sin(angle - spread),
  );
  final p2 = Offset(
    tip.dx - size * math.cos(angle + spread),
    tip.dy - size * math.sin(angle + spread),
  );
  final path = Path()
    ..moveTo(tip.dx, tip.dy)
    ..lineTo(p1.dx, p1.dy)
    ..lineTo(p2.dx, p2.dy)
    ..close();
  canvas.drawPath(path, Paint()..color = color);
}

void _drawDashedPath(Canvas canvas, Path source, Paint paint) {
  const double dashLen = 5.0;
  const double gapLen = 4.0;
  for (final metric in source.computeMetrics()) {
    double dist = 0.0;
    while (dist < metric.length) {
      final end = math.min(dist + dashLen, metric.length);
      canvas.drawPath(metric.extractPath(dist, end), paint);
      dist += dashLen + gapLen;
    }
  }
}

void _drawDashedRRect(Canvas canvas, RRect rrect, Paint paint) {
  _drawDashedPath(canvas, Path()..addRRect(rrect), paint);
}
