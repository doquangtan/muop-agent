import 'dart:math' as math;

/// Loại sơ đồ Mermaid được nhận diện từ phần đầu khối mã.
enum MermaidDiagramType {
  flowchart,
  sequence,
  state,
  classDiagram,
  erDiagram,
  pie,
  unsupported,
}

/// Hướng bố cục của sơ đồ dạng đồ thị.
enum MermaidDirection {
  topDown,
  bottomUp,
  leftRight,
  rightLeft;

  bool get isHorizontal =>
      this == MermaidDirection.leftRight || this == MermaidDirection.rightLeft;

  String get shortCode {
    switch (this) {
      case MermaidDirection.topDown:
        return 'TD';
      case MermaidDirection.bottomUp:
        return 'BT';
      case MermaidDirection.leftRight:
        return 'LR';
      case MermaidDirection.rightLeft:
        return 'RL';
    }
  }
}

/// Hình dạng của một nút trong sơ đồ Mermaid.
enum MermaidNodeShape {
  rect,
  rounded,
  stadium,
  subroutine,
  database,
  circle,
  doubleCircle,
  diamond,
  hexagon,
  parallelogram,
  stateStart,
  stateEnd,
}

/// Kiểu đường nối giữa hai nút.
enum MermaidEdgeStyle {
  solid,
  dashed,
  thick,
  invisible,
}

class MermaidNode {
  MermaidNode({
    required this.id,
    required this.label,
    this.shape = MermaidNodeShape.rect,
    this.subgraphId,
    this.hasExplicitDefinition = false,
  });

  final String id;
  String label;
  MermaidNodeShape shape;
  String? subgraphId;
  bool hasExplicitDefinition;
}

class MermaidEdge {
  const MermaidEdge({
    required this.from,
    required this.to,
    this.label = '',
    this.style = MermaidEdgeStyle.solid,
    this.hasArrowStart = false,
    this.hasArrowEnd = true,
  });

  final String from;
  final String to;
  final String label;
  final MermaidEdgeStyle style;
  final bool hasArrowStart;
  final bool hasArrowEnd;
}

class MermaidSubgraph {
  MermaidSubgraph({
    required this.id,
    required this.title,
    this.parentId,
    this.direction,
  });

  final String id;
  final String title;
  final String? parentId;
  MermaidDirection? direction;
  final List<String> nodeIds = [];
}

class MermaidParticipant {
  const MermaidParticipant({
    required this.id,
    required this.label,
    this.isActor = false,
  });

  final String id;
  final String label;
  final bool isActor;
}

enum MermaidSequenceItemKind {
  message,
  note,
  blockStart,
  blockElse,
  blockEnd,
}

class MermaidSequenceItem {
  const MermaidSequenceItem({
    required this.kind,
    this.fromId = '',
    this.toId = '',
    this.text = '',
    this.dashed = false,
    this.openArrow = false,
    this.crossEnd = false,
    this.blockKind = '',
    this.notePosition = 'over',
    this.number,
  });

  final MermaidSequenceItemKind kind;
  final String fromId;
  final String toId;
  final String text;
  final bool dashed;
  final bool openArrow;
  final bool crossEnd;
  final String blockKind;
  final String notePosition;
  final int? number;
}

class MermaidPieSlice {
  const MermaidPieSlice({required this.label, required this.value});

  final String label;
  final double value;
}

class MermaidDiagram {
  const MermaidDiagram({
    required this.type,
    required this.headerLabel,
    this.title = '',
    this.direction = MermaidDirection.topDown,
    this.nodes = const [],
    this.edges = const [],
    this.subgraphs = const [],
    this.participants = const [],
    this.sequenceItems = const [],
    this.pieSlices = const [],
    this.pieShowData = false,
    this.unsupportedKeyword = '',
  });

  final MermaidDiagramType type;
  final String headerLabel;
  final String title;
  final MermaidDirection direction;
  final List<MermaidNode> nodes;
  final List<MermaidEdge> edges;
  final List<MermaidSubgraph> subgraphs;
  final List<MermaidParticipant> participants;
  final List<MermaidSequenceItem> sequenceItems;
  final List<MermaidPieSlice> pieSlices;
  final bool pieShowData;
  final String unsupportedKeyword;

  bool get isSupportedGraph =>
      type == MermaidDiagramType.flowchart ||
      type == MermaidDiagramType.state ||
      type == MermaidDiagramType.classDiagram ||
      type == MermaidDiagramType.erDiagram;

  bool get hasRenderableContent {
    switch (type) {
      case MermaidDiagramType.flowchart:
      case MermaidDiagramType.state:
      case MermaidDiagramType.classDiagram:
      case MermaidDiagramType.erDiagram:
        return nodes.isNotEmpty;
      case MermaidDiagramType.sequence:
        return participants.isNotEmpty && sequenceItems.isNotEmpty;
      case MermaidDiagramType.pie:
        return pieSlices.isNotEmpty;
      case MermaidDiagramType.unsupported:
        return false;
    }
  }
}

/// Bộ phân tích cú pháp Mermaid thuần Dart (hỗ trợ Flowchart, State, Sequence, Class, ER, Pie).
class MermaidParser {
  const MermaidParser._();

  static MermaidDiagram parse(String rawCode) {
    final cleaned = _preprocess(rawCode);
    final lines = cleaned.lines;
    if (lines.isEmpty) {
      return const MermaidDiagram(
        type: MermaidDiagramType.unsupported,
        headerLabel: 'MERMAID',
      );
    }

    final firstLine = lines.first.trim();
    final lowerFirst = firstLine.toLowerCase();

    if (lowerFirst == 'sequencediagram' ||
        lowerFirst.startsWith('sequencediagram ')) {
      return _parseSequence(lines.skip(1).toList(), title: cleaned.title);
    }

    if (lowerFirst == 'statediagram' ||
        lowerFirst.startsWith('statediagram ') ||
        lowerFirst == 'statediagram-v2' ||
        lowerFirst.startsWith('statediagram-v2 ')) {
      return _parseStateDiagram(lines.skip(1).toList(), title: cleaned.title);
    }

    if (lowerFirst == 'classdiagram' ||
        lowerFirst.startsWith('classdiagram ')) {
      return _parseClassDiagram(lines.skip(1).toList(), title: cleaned.title);
    }

    if (lowerFirst == 'erdiagram' || lowerFirst.startsWith('erdiagram ')) {
      return _parseErDiagram(lines.skip(1).toList(), title: cleaned.title);
    }

    if (lowerFirst == 'pie' || lowerFirst.startsWith('pie ')) {
      return _parsePie(firstLine, lines.skip(1).toList(), title: cleaned.title);
    }

    final flowMatch = RegExp(
      r'^(flowchart|graph)\b(?:\s+([a-zA-Z]{2}))?(.*)$',
      caseSensitive: false,
    ).firstMatch(firstLine);
    if (flowMatch != null) {
      final dir = _parseDirection(flowMatch.group(2)) ?? MermaidDirection.topDown;
      return _parseFlowchart(
        lines.skip(1).toList(),
        initialDirection: dir,
        title: cleaned.title,
      );
    }

    final keyword = firstLine.split(RegExp(r'\s+')).first;
    return MermaidDiagram(
      type: MermaidDiagramType.unsupported,
      headerLabel: keyword.toUpperCase(),
      title: cleaned.title,
      unsupportedKeyword: keyword,
    );
  }

  static ({List<String> lines, String title}) _preprocess(String raw) {
    var text = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n');

    // Loại bỏ YAML frontmatter (---\n...\n---) ở đầu
    final fmMatch = RegExp(r'^\s*---\n([\s\S]*?)\n---\s*\n').firstMatch(text);
    var title = '';
    if (fmMatch != null) {
      final yaml = fmMatch.group(1) ?? '';
      final titleMatch = RegExp(r'^title:\s*(.+)$', multiLine: true).firstMatch(yaml);
      if (titleMatch != null) {
        title = _unquote((titleMatch.group(1) ?? '').trim());
      }
      text = text.substring(fmMatch.end);
    }

    // Loại bỏ khối %%{init: ...}%% (có thể nhiều dòng)
    text = text.replaceAll(RegExp(r'%%\{[\s\S]*?\}%%', multiLine: true), '');

    final rawLines = text.split('\n');
    final result = <String>[];
    for (final line in rawLines) {
      final stripped = _stripLineComment(line).trim();
      if (stripped.isEmpty) continue;
      if (stripped.toLowerCase().startsWith('title ') && result.isNotEmpty) {
        if (title.isEmpty) {
          title = _unquote(stripped.substring(6).trim());
        }
        continue;
      }
      result.add(stripped);
    }
    return (lines: result, title: title);
  }

  static String _stripLineComment(String line) {
    String? quote;
    for (int i = 0; i < line.length - 1; i++) {
      final ch = line[i];
      if (quote != null) {
        if (ch == quote && (i == 0 || line[i - 1] != '\\')) {
          quote = null;
        }
        continue;
      }
      if (ch == '"' || ch == "'" || ch == '`') {
        quote = ch;
        continue;
      }
      if (ch == '%' && line[i + 1] == '%') {
        return line.substring(0, i);
      }
    }
    return line;
  }

  static MermaidDirection? _parseDirection(String? token) {
    switch ((token ?? '').trim().toUpperCase()) {
      case 'TD':
      case 'TB':
        return MermaidDirection.topDown;
      case 'BT':
        return MermaidDirection.bottomUp;
      case 'LR':
        return MermaidDirection.leftRight;
      case 'RL':
        return MermaidDirection.rightLeft;
      default:
        return null;
    }
  }

  static List<String> _splitStatements(List<String> lines) {
    final statements = <String>[];
    for (final line in lines) {
      String? quote;
      int bracketDepth = 0;
      int start = 0;
      for (int i = 0; i < line.length; i++) {
        final ch = line[i];
        if (quote != null) {
          if (ch == quote && (i == 0 || line[i - 1] != '\\')) {
            quote = null;
          }
          continue;
        }
        if (ch == '"' || ch == "'" || ch == '`') {
          quote = ch;
          continue;
        }
        if (ch == '[' || ch == '(' || ch == '{') {
          bracketDepth++;
        } else if (ch == ']' || ch == ')' || ch == '}') {
          if (bracketDepth > 0) bracketDepth--;
        } else if (ch == ';' && bracketDepth == 0) {
          final part = line.substring(start, i).trim();
          if (part.isNotEmpty) statements.add(part);
          start = i + 1;
        }
      }
      final tail = line.substring(start).trim();
      if (tail.isNotEmpty) statements.add(tail);
    }
    return statements;
  }

  // ---------------- FLOWCHART / GRAPH ----------------

  static MermaidDiagram _parseFlowchart(
    List<String> rawLines, {
    required MermaidDirection initialDirection,
    required String title,
  }) {
    final statements = _splitStatements(rawLines);
    var direction = initialDirection;
    final nodes = <String, MermaidNode>{};
    final edges = <MermaidEdge>[];
    final subgraphs = <MermaidSubgraph>[];
    final subgraphStack = <MermaidSubgraph>[];
    int autoSgCounter = 0;

    MermaidNode ensureNode(_ParsedNodeToken token) {
      final existing = nodes[token.id];
      final activeSgId =
          subgraphStack.isNotEmpty ? subgraphStack.last.id : null;
      if (existing == null) {
        final created = MermaidNode(
          id: token.id,
          label: token.hasExplicitShape ? token.label : token.id,
          shape: token.shape,
          subgraphId: activeSgId,
          hasExplicitDefinition: token.hasExplicitShape,
        );
        nodes[token.id] = created;
        if (activeSgId != null) {
          subgraphStack.last.nodeIds.add(token.id);
        }
        return created;
      }
      if (token.hasExplicitShape && !existing.hasExplicitDefinition) {
        existing.label = token.label;
        existing.shape = token.shape;
        existing.hasExplicitDefinition = true;
      } else if (token.hasExplicitShape && token.label.isNotEmpty) {
        existing.label = token.label;
        existing.shape = token.shape;
      }
      if (existing.subgraphId == null && activeSgId != null) {
        existing.subgraphId = activeSgId;
        subgraphStack.last.nodeIds.add(existing.id);
      }
      return existing;
    }

    for (final stmt in statements) {
      final lower = stmt.toLowerCase();

      // Bỏ qua các lệnh định dạng CSS/link/click/accessibility
      if (lower.startsWith('classdef ') ||
          lower.startsWith('class ') ||
          lower.startsWith('style ') ||
          lower.startsWith('linkstyle ') ||
          lower.startsWith('click ') ||
          lower.startsWith('acctitle') ||
          lower.startsWith('accdescr')) {
        continue;
      }

      if (lower.startsWith('direction ')) {
        final dir = _parseDirection(stmt.substring(10));
        if (dir != null) {
          if (subgraphStack.isNotEmpty) {
            subgraphStack.last.direction = dir;
          } else {
            direction = dir;
          }
        }
        continue;
      }

      if (lower == 'end') {
        if (subgraphStack.isNotEmpty) {
          subgraphStack.removeLast();
        }
        continue;
      }

      if (lower == 'subgraph' || lower.startsWith('subgraph ')) {
        final rest = stmt.length > 8 ? stmt.substring(8).trim() : '';
        final parsedSg = _parseSubgraphHeader(rest, ++autoSgCounter);
        final sg = MermaidSubgraph(
          id: parsedSg.id,
          title: parsedSg.title,
          parentId: subgraphStack.isNotEmpty ? subgraphStack.last.id : null,
        );
        subgraphs.add(sg);
        subgraphStack.add(sg);
        continue;
      }

      final chain = _tokenizeFlowChain(stmt);
      if (chain.nodes.isEmpty) continue;

      if (chain.edges.isEmpty) {
        for (final group in chain.nodes) {
          for (final rawNode in _splitAmpersandGroup(group)) {
            final parsed = _parseNodeToken(rawNode);
            if (parsed != null) ensureNode(parsed);
          }
        }
      } else {
        for (int idx = 0; idx < chain.edges.length; idx++) {
          final leftGroup = _splitAmpersandGroup(chain.nodes[idx]);
          final rightGroup = _splitAmpersandGroup(chain.nodes[idx + 1]);
          final op = chain.edges[idx];

          final leftIds = <String>[];
          for (final rawLeft in leftGroup) {
            final parsed = _parseNodeToken(rawLeft);
            if (parsed != null) {
              leftIds.add(ensureNode(parsed).id);
            }
          }
          final rightIds = <String>[];
          for (final rawRight in rightGroup) {
            final parsed = _parseNodeToken(rawRight);
            if (parsed != null) {
              rightIds.add(ensureNode(parsed).id);
            }
          }

          for (final l in leftIds) {
            for (final r in rightIds) {
              edges.add(
                MermaidEdge(
                  from: l,
                  to: r,
                  label: op.label,
                  style: op.style,
                  hasArrowStart: op.hasArrowStart,
                  hasArrowEnd: op.hasArrowEnd,
                ),
              );
            }
          }
        }
      }
    }

    return MermaidDiagram(
      type: MermaidDiagramType.flowchart,
      headerLabel: 'FLOWCHART ${direction.shortCode}',
      title: title,
      direction: direction,
      nodes: nodes.values.toList(),
      edges: edges,
      subgraphs: subgraphs,
    );
  }

  static ({String id, String title}) _parseSubgraphHeader(
    String rest,
    int counter,
  ) {
    if (rest.isEmpty) {
      return (id: '__sg_$counter', title: 'Nhóm $counter');
    }
    // Dạng: sg_id [Tiêu đề nhóm]
    final bracketMatch = RegExp(r'^([a-zA-Z0-9_.-]+)\s*\[(.+)\]$').firstMatch(rest);
    if (bracketMatch != null) {
      final id = bracketMatch.group(1)!.trim();
      final title = _cleanLabel(bracketMatch.group(2)!);
      return (id: id, title: title.isEmpty ? id : title);
    }
    // Dạng: sg_id "Tiêu đề nhóm"
    final quoteMatch = RegExp(r'^([a-zA-Z0-9_.-]+)\s+"(.+)"$').firstMatch(rest);
    if (quoteMatch != null) {
      final id = quoteMatch.group(1)!.trim();
      final title = _cleanLabel(quoteMatch.group(2)!);
      return (id: id, title: title.isEmpty ? id : title);
    }
    final cleaned = _cleanLabel(rest);
    final sanitizedId = cleaned.replaceAll(RegExp(r'[^a-zA-Z0-9_]+'), '_');
    return (
      id: sanitizedId.isEmpty ? '__sg_$counter' : 'sg_${counter}_$sanitizedId',
      title: cleaned,
    );
  }

  static List<String> _splitAmpersandGroup(String group) {
    final parts = <String>[];
    String? quote;
    int depth = 0;
    int start = 0;
    for (int i = 0; i < group.length; i++) {
      final ch = group[i];
      if (quote != null) {
        if (ch == quote && (i == 0 || group[i - 1] != '\\')) quote = null;
        continue;
      }
      if (ch == '"' || ch == "'" || ch == '`') {
        quote = ch;
        continue;
      }
      if (ch == '[' || ch == '(' || ch == '{') {
        depth++;
      } else if (ch == ']' || ch == ')' || ch == '}') {
        if (depth > 0) depth--;
      } else if (ch == '&' && depth == 0) {
        final s = group.substring(start, i).trim();
        if (s.isNotEmpty) parts.add(s);
        start = i + 1;
      }
    }
    final tail = group.substring(start).trim();
    if (tail.isNotEmpty) parts.add(tail);
    return parts;
  }

  static ({List<String> nodes, List<_ParsedEdgeOp> edges}) _tokenizeFlowChain(
    String stmt,
  ) {
    final nodes = <String>[];
    final edges = <_ParsedEdgeOp>[];
    String? quote;
    int depth = 0;
    int segmentStart = 0;
    int i = 0;

    while (i < stmt.length) {
      final ch = stmt[i];
      if (quote != null) {
        if (ch == quote && (i == 0 || stmt[i - 1] != '\\')) quote = null;
        i++;
        continue;
      }
      if (ch == '"' || ch == "'" || ch == '`') {
        quote = ch;
        i++;
        continue;
      }
      if (ch == '[' || ch == '(' || ch == '{') {
        depth++;
        i++;
        continue;
      }
      if (ch == ']' || ch == ')' || ch == '}') {
        if (depth > 0) depth--;
        i++;
        continue;
      }

      if (depth == 0) {
        final match = _matchEdgeOperatorAt(stmt, i);
        if (match != null) {
          final leftNode = stmt.substring(segmentStart, i).trim();
          if (leftNode.isNotEmpty) {
            nodes.add(leftNode);
            edges.add(match.op);
            i = match.nextIndex;
            segmentStart = i;
            continue;
          }
        }
      }
      i++;
    }

    final lastNode = stmt.substring(segmentStart).trim();
    if (lastNode.isNotEmpty) {
      nodes.add(lastNode);
    }

    // Nếu số cạnh >= số nút (ví dụ cuối dòng cụt), cắt bớt cạnh thừa
    while (edges.length >= nodes.length && edges.isNotEmpty) {
      edges.removeLast();
    }
    return (nodes: nodes, edges: edges);
  }

  static ({_ParsedEdgeOp op, int nextIndex})? _matchEdgeOperatorAt(
    String s,
    int index,
  ) {
    // Phải ở đầu chuỗi hoặc sau khoảng trắng/ngoặc đóng/chữ số/ký tự id
    final sub = s.substring(index);

    // 1. Dạng inline label giữa 2 dấu gạch:
    //    -- label --> , -- label --- , -. label .-> , == label ==>
    final inlineText = RegExp(
      r'^(?:--\s+(.+?)\s+(-->|---)|-\.\s*(.+?)\s*\.->|==\s+(.+?)\s+(==>|===))',
    ).firstMatch(sub);
    if (inlineText != null) {
      final rawMatch = inlineText.group(0)!;
      if (inlineText.group(1) != null) {
        final arrow = inlineText.group(2)!;
        return (
          op: _ParsedEdgeOp(
            label: _cleanLabel(inlineText.group(1)!),
            style: MermaidEdgeStyle.solid,
            hasArrowEnd: arrow == '-->',
          ),
          nextIndex: index + rawMatch.length,
        );
      }
      if (inlineText.group(3) != null) {
        return (
          op: _ParsedEdgeOp(
            label: _cleanLabel(inlineText.group(3)!),
            style: MermaidEdgeStyle.dashed,
            hasArrowEnd: true,
          ),
          nextIndex: index + rawMatch.length,
        );
      }
      if (inlineText.group(4) != null) {
        final arrow = inlineText.group(5)!;
        return (
          op: _ParsedEdgeOp(
            label: _cleanLabel(inlineText.group(4)!),
            style: MermaidEdgeStyle.thick,
            hasArrowEnd: arrow == '==>',
          ),
          nextIndex: index + rawMatch.length,
        );
      }
    }

    // 2. Dạng toán tử mũi tên chuẩn (+ tùy chọn |nhãn| ngay sau)
    final opRegex = RegExp(
      r'^(<==+>|<-\.+->|<--+>|-\.+->|-\.+-|==+>|===+|--+>|-->|->|--+x|--+o|---+|\~\~\~+)(?:\s*\|([^|]*)\|)?',
    ).firstMatch(sub);
    if (opRegex != null) {
      final opStr = opRegex.group(1)!;
      // Tránh bắt nhầm dấu gạch nối trong id (ví dụ node-a) nếu là '->' không có khoảng trắng?
      // Thực tế '-' đơn lẻ không khớp vì regex yêu cầu >= 2 ký tự ('->', '-->', '---', ...)
      final label = opRegex.group(2) != null ? _cleanLabel(opRegex.group(2)!) : '';

      MermaidEdgeStyle style = MermaidEdgeStyle.solid;
      if (opStr.contains('.')) {
        style = MermaidEdgeStyle.dashed;
      } else if (opStr.contains('=')) {
        style = MermaidEdgeStyle.thick;
      } else if (opStr.contains('~')) {
        style = MermaidEdgeStyle.invisible;
      }

      final hasStart = opStr.startsWith('<');
      final hasEnd = opStr.endsWith('>') || opStr.endsWith('x') || opStr.endsWith('o');

      return (
        op: _ParsedEdgeOp(
          label: label,
          style: style,
          hasArrowStart: hasStart,
          hasArrowEnd: hasEnd,
        ),
        nextIndex: index + opRegex.group(0)!.length,
      );
    }

    return null;
  }

  static _ParsedNodeToken? _parseNodeToken(String raw) {
    var token = raw.trim();
    if (token.isEmpty) return null;

    // Loại bỏ :::className ở cuối
    token = token.replaceFirst(RegExp(r':::[a-zA-Z0-9_-]+\s*$'), '').trim();
    if (token.isEmpty) return null;

    // Tìm điểm bắt đầu phần định nghĩa hình dạng ([ , (, {)
    int shapeStart = -1;
    for (int i = 0; i < token.length; i++) {
      final ch = token[i];
      if (ch == '[' || ch == '(' || ch == '{') {
        shapeStart = i;
        break;
      }
    }

    if (shapeStart <= 0) {
      // Chỉ là ID thuần (hoặc không có tên ID trước ngoặc)
      final id = token.replaceAll(RegExp(r'^["`]+|["`]+$'), '').trim();
      if (id.isEmpty) return null;
      return _ParsedNodeToken(
        id: id,
        label: id,
        shape: MermaidNodeShape.rect,
        hasExplicitShape: false,
      );
    }

    final id = token.substring(0, shapeStart).trim();
    final rest = token.substring(shapeStart).trim();

    final shapePairs = <({String open, String close, MermaidNodeShape shape})>[
      (open: '(((', close: ')))', shape: MermaidNodeShape.doubleCircle),
      (open: '((', close: '))', shape: MermaidNodeShape.circle),
      (open: '([', close: '])', shape: MermaidNodeShape.stadium),
      (open: '[(', close: ')]', shape: MermaidNodeShape.database),
      (open: '[[', close: ']]', shape: MermaidNodeShape.subroutine),
      (open: '[/', close: '/]', shape: MermaidNodeShape.parallelogram),
      (open: '[\\', close: '\\]', shape: MermaidNodeShape.parallelogram),
      (open: '[/', close: '\\]', shape: MermaidNodeShape.parallelogram),
      (open: '{{', close: '}}', shape: MermaidNodeShape.hexagon),
      (open: '{', close: '}', shape: MermaidNodeShape.diamond),
      (open: '(', close: ')', shape: MermaidNodeShape.rounded),
      (open: '[', close: ']', shape: MermaidNodeShape.rect),
    ];

    for (final pair in shapePairs) {
      if (rest.startsWith(pair.open) &&
          rest.endsWith(pair.close) &&
          rest.length >= pair.open.length + pair.close.length) {
        final inner = rest.substring(
          pair.open.length,
          rest.length - pair.close.length,
        );
        return _ParsedNodeToken(
          id: id,
          label: _cleanLabel(inner),
          shape: pair.shape,
          hasExplicitShape: true,
        );
      }
    }

    return _ParsedNodeToken(
      id: id,
      label: id,
      shape: MermaidNodeShape.rect,
      hasExplicitShape: false,
    );
  }

  // ---------------- STATE DIAGRAM ----------------

  static MermaidDiagram _parseStateDiagram(
    List<String> rawLines, {
    required String title,
  }) {
    final statements = _splitStatements(rawLines);
    var direction = MermaidDirection.topDown;
    final nodes = <String, MermaidNode>{};
    final edges = <MermaidEdge>[];
    final subgraphs = <MermaidSubgraph>[];
    final subgraphStack = <MermaidSubgraph>[];
    int sgCounter = 0;

    MermaidNode ensureStateNode(String rawId, {required bool asSource}) {
      var id = rawId.trim();
      if (id == '[*]') {
        final specialId = asSource ? '__state_start__' : '__state_end__';
        return nodes.putIfAbsent(
          specialId,
          () => MermaidNode(
            id: specialId,
            label: '',
            shape: asSource
                ? MermaidNodeShape.stateStart
                : MermaidNodeShape.stateEnd,
            subgraphId: subgraphStack.isNotEmpty ? subgraphStack.last.id : null,
            hasExplicitDefinition: true,
          ),
        );
      }
      final existing = nodes[id];
      final activeSg = subgraphStack.isNotEmpty ? subgraphStack.last.id : null;
      if (existing != null) return existing;
      final created = MermaidNode(
        id: id,
        label: id,
        shape: MermaidNodeShape.rounded,
        subgraphId: activeSg,
      );
      nodes[id] = created;
      if (activeSg != null) subgraphStack.last.nodeIds.add(id);
      return created;
    }

    for (final stmt in statements) {
      final lower = stmt.toLowerCase();
      if (lower.startsWith('direction ')) {
        final dir = _parseDirection(stmt.substring(10));
        if (dir != null) {
          if (subgraphStack.isNotEmpty) {
            subgraphStack.last.direction = dir;
          } else {
            direction = dir;
          }
        }
        continue;
      }
      if (lower == 'end' || stmt == '}') {
        if (subgraphStack.isNotEmpty) subgraphStack.removeLast();
        continue;
      }

      // state "Label" as S1
      final aliasMatch = RegExp(
        r'^state\s+"([^"]+)"\s+as\s+([a-zA-Z0-9_.-]+)\s*$',
        caseSensitive: false,
      ).firstMatch(stmt);
      if (aliasMatch != null) {
        final label = _cleanLabel(aliasMatch.group(1)!);
        final id = aliasMatch.group(2)!;
        final node = ensureStateNode(id, asSource: true);
        node.label = label;
        node.hasExplicitDefinition = true;
        continue;
      }

      // state Composite {
      final compositeMatch = RegExp(
        r'^state\s+(?:"([^"]+)"\s+as\s+)?([a-zA-Z0-9_.-]+)\s*\{$',
        caseSensitive: false,
      ).firstMatch(stmt);
      if (compositeMatch != null) {
        final titleText = _cleanLabel(
          compositeMatch.group(1) ?? compositeMatch.group(2)!,
        );
        final id = 'sg_${++sgCounter}_${compositeMatch.group(2)!}';
        final sg = MermaidSubgraph(
          id: id,
          title: titleText,
          parentId: subgraphStack.isNotEmpty ? subgraphStack.last.id : null,
        );
        subgraphs.add(sg);
        subgraphStack.add(sg);
        continue;
      }

      // A --> B : label
      final transMatch = RegExp(
        r'^(\[\*\]|[a-zA-Z0-9_]+(?:-[a-zA-Z0-9_]+)*)\s*(-->|->)\s*(\[\*\]|[a-zA-Z0-9_]+(?:-[a-zA-Z0-9_]+)*)(?:\s*:\s*(.+))?$',
      ).firstMatch(stmt);
      if (transMatch != null) {
        final fromNode = ensureStateNode(transMatch.group(1)!, asSource: true);
        final toNode = ensureStateNode(transMatch.group(3)!, asSource: false);
        final label = transMatch.group(4) != null
            ? _cleanLabel(transMatch.group(4)!)
            : '';
        edges.add(MermaidEdge(from: fromNode.id, to: toNode.id, label: label));
        continue;
      }

      // State1 : Mô tả
      final descMatch = RegExp(r'^([a-zA-Z0-9_.-]+)\s*:\s*(.+)$').firstMatch(stmt);
      if (descMatch != null) {
        final id = descMatch.group(1)!;
        final desc = _cleanLabel(descMatch.group(2)!);
        final node = ensureStateNode(id, asSource: true);
        node.label = '$id\n$desc';
        node.hasExplicitDefinition = true;
      }
    }

    return MermaidDiagram(
      type: MermaidDiagramType.state,
      headerLabel: 'STATE DIAGRAM',
      title: title,
      direction: direction,
      nodes: nodes.values.toList(),
      edges: edges,
      subgraphs: subgraphs,
    );
  }

  // ---------------- SEQUENCE DIAGRAM ----------------

  static MermaidDiagram _parseSequence(
    List<String> lines, {
    required String title,
  }) {
    final participants = <String, MermaidParticipant>{};
    final items = <MermaidSequenceItem>[];
    bool autoNumber = false;
    int seqNumber = 0;

    void ensureParticipant(String id, {String? label, bool isActor = false}) {
      final cleanId = id.trim();
      if (cleanId.isEmpty) return;
      if (!participants.containsKey(cleanId)) {
        participants[cleanId] = MermaidParticipant(
          id: cleanId,
          label: label ?? cleanId,
          isActor: isActor,
        );
      } else if (label != null) {
        participants[cleanId] = MermaidParticipant(
          id: cleanId,
          label: label,
          isActor: isActor || participants[cleanId]!.isActor,
        );
      }
    }

    for (final line in lines) {
      final lower = line.toLowerCase();

      if (lower == 'autonumber') {
        autoNumber = true;
        continue;
      }

      if (lower.startsWith('activate ') ||
          lower.startsWith('deactivate ') ||
          lower.startsWith('box ') ||
          lower.startsWith('link ') ||
          lower.startsWith('links ') ||
          lower.startsWith('properties ')) {
        continue;
      }

      final partMatch = RegExp(
        r'^(participant|actor)\s+([a-zA-Z0-9_.-]+)(?:\s+as\s+(.+))?$',
        caseSensitive: false,
      ).firstMatch(line);
      if (partMatch != null) {
        final isActor = partMatch.group(1)!.toLowerCase() == 'actor';
        final id = partMatch.group(2)!;
        final label = partMatch.group(3) != null
            ? _cleanLabel(partMatch.group(3)!)
            : id;
        ensureParticipant(id, label: label, isActor: isActor);
        continue;
      }

      // Note right of A: text / Note over A,B: text
      final noteMatch = RegExp(
        r'^note\s+(left of|right of|over)\s+([^:]+):\s*(.*)$',
        caseSensitive: false,
      ).firstMatch(line);
      if (noteMatch != null) {
        final pos = noteMatch.group(1)!.toLowerCase();
        final targets = noteMatch
            .group(2)!
            .split(',')
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList();
        if (targets.isNotEmpty) {
          for (final t in targets) {
            ensureParticipant(t);
          }
          items.add(
            MermaidSequenceItem(
              kind: MermaidSequenceItemKind.note,
              fromId: targets.first,
              toId: targets.last,
              text: _cleanLabel(noteMatch.group(3)!),
              notePosition: pos,
            ),
          );
        }
        continue;
      }

      // Control blocks: alt / opt / loop / par / critical / rect / else / and / option / end
      final blockStartMatch = RegExp(
        r'^(alt|opt|loop|par|critical|rect)\b\s*(.*)$',
        caseSensitive: false,
      ).firstMatch(line);
      if (blockStartMatch != null) {
        items.add(
          MermaidSequenceItem(
            kind: MermaidSequenceItemKind.blockStart,
            blockKind: blockStartMatch.group(1)!.toUpperCase(),
            text: _cleanLabel(blockStartMatch.group(2) ?? ''),
          ),
        );
        continue;
      }

      final blockElseMatch = RegExp(
        r'^(else|and|option)\b\s*(.*)$',
        caseSensitive: false,
      ).firstMatch(line);
      if (blockElseMatch != null) {
        items.add(
          MermaidSequenceItem(
            kind: MermaidSequenceItemKind.blockElse,
            blockKind: blockElseMatch.group(1)!.toUpperCase(),
            text: _cleanLabel(blockElseMatch.group(2) ?? ''),
          ),
        );
        continue;
      }

      if (lower == 'end') {
        items.add(
          const MermaidSequenceItem(kind: MermaidSequenceItemKind.blockEnd),
        );
        continue;
      }

      // Messages: A->>+B: text
      final msgMatch = RegExp(
        r'^([a-zA-Z0-9_.]+(?:-[a-zA-Z0-9_.]+)*)\s*(-->>|->>|-->|->|--x|-x|--\)|-\))([+-]?)\s*([a-zA-Z0-9_.]+(?:-[a-zA-Z0-9_.]+)*)\s*:\s*(.*)$',
      ).firstMatch(line);
      if (msgMatch != null) {
        final from = msgMatch.group(1)!;
        final arrow = msgMatch.group(2)!;
        final to = msgMatch.group(4)!;
        final msgText = _cleanLabel(msgMatch.group(5)!);

        ensureParticipant(from);
        ensureParticipant(to);
        if (autoNumber) seqNumber++;

        items.add(
          MermaidSequenceItem(
            kind: MermaidSequenceItemKind.message,
            fromId: from,
            toId: to,
            text: msgText,
            dashed: arrow.startsWith('--'),
            openArrow: arrow == '->' || arrow == '-->' || arrow.endsWith(')'),
            crossEnd: arrow.endsWith('x'),
            number: autoNumber ? seqNumber : null,
          ),
        );
      }
    }

    return MermaidDiagram(
      type: MermaidDiagramType.sequence,
      headerLabel: 'SEQUENCE DIAGRAM',
      title: title,
      participants: participants.values.toList(),
      sequenceItems: items,
    );
  }

  // ---------------- CLASS DIAGRAM ----------------

  static MermaidDiagram _parseClassDiagram(
    List<String> rawLines, {
    required String title,
  }) {
    final nodes = <String, MermaidNode>{};
    final membersByClass = <String, List<String>>{};
    final edges = <MermaidEdge>[];
    var direction = MermaidDirection.topDown;
    String? currentClass;

    MermaidNode ensureClass(String id) {
      return nodes.putIfAbsent(
        id,
        () => MermaidNode(
          id: id,
          label: id,
          shape: MermaidNodeShape.rect,
          hasExplicitDefinition: true,
        ),
      );
    }

    for (final line in rawLines) {
      final lower = line.toLowerCase();
      if (lower.startsWith('direction ')) {
        direction = _parseDirection(line.substring(10)) ?? direction;
        continue;
      }
      if (currentClass != null) {
        if (line == '}') {
          currentClass = null;
        } else if (line.isNotEmpty) {
          (membersByClass[currentClass] ??= []).add(line);
        }
        continue;
      }

      final classBlockMatch = RegExp(
        r'^class\s+([a-zA-Z0-9_.-]+)(?:\s*\{)?\s*$',
      ).firstMatch(line);
      if (classBlockMatch != null) {
        final name = classBlockMatch.group(1)!;
        ensureClass(name);
        if (line.endsWith('{')) {
          currentClass = name;
        }
        continue;
      }

      // Relationships
      final relMatch = RegExp(
        r'^([a-zA-Z0-9_]+(?:-[a-zA-Z0-9_]+)*)(?:\s+"[^"]*")?\s*(<\|--|--\|>|\*--|--\*|o--|--o|<\|\.\.|\.\.\|>|\.\.>|\.\.<|-->|<--|--|\.\.)\s*(?:"[^"]*"\s+)?([a-zA-Z0-9_]+(?:-[a-zA-Z0-9_]+)*)(?:\s*:\s*(.+))?$',
      ).firstMatch(line);
      if (relMatch != null) {
        final left = relMatch.group(1)!;
        final op = relMatch.group(2)!;
        final right = relMatch.group(3)!;
        final label = relMatch.group(4) != null
            ? _cleanLabel(relMatch.group(4)!)
            : '';
        ensureClass(left);
        ensureClass(right);
        final isDashed = op.contains('..');
        final hasStart = op.startsWith('<');
        final hasEnd = op.endsWith('>') || !hasStart;
        edges.add(
          MermaidEdge(
            from: left,
            to: right,
            label: label,
            style: isDashed ? MermaidEdgeStyle.dashed : MermaidEdgeStyle.solid,
            hasArrowStart: hasStart,
            hasArrowEnd: hasEnd,
          ),
        );
        continue;
      }

      final memberMatch = RegExp(r'^([a-zA-Z0-9_.-]+)\s*:\s*(.+)$').firstMatch(line);
      if (memberMatch != null) {
        final name = memberMatch.group(1)!;
        ensureClass(name);
        (membersByClass[name] ??= []).add(memberMatch.group(2)!.trim());
      }
    }

    for (final entry in membersByClass.entries) {
      final node = nodes[entry.key];
      if (node != null && entry.value.isNotEmpty) {
        final preview = entry.value.take(6).join('\n');
        final extra = entry.value.length > 6
            ? '\n(+${entry.value.length - 6} mục)'
            : '';
        node.label = '${entry.key}\n────────\n$preview$extra';
      }
    }

    return MermaidDiagram(
      type: MermaidDiagramType.classDiagram,
      headerLabel: 'CLASS DIAGRAM',
      title: title,
      direction: direction,
      nodes: nodes.values.toList(),
      edges: edges,
    );
  }

  // ---------------- ER DIAGRAM ----------------

  static MermaidDiagram _parseErDiagram(
    List<String> rawLines, {
    required String title,
  }) {
    final nodes = <String, MermaidNode>{};
    final attrsByEntity = <String, List<String>>{};
    final edges = <MermaidEdge>[];
    String? currentEntity;

    MermaidNode ensureEntity(String id) {
      return nodes.putIfAbsent(
        id,
        () => MermaidNode(
          id: id,
          label: id,
          shape: MermaidNodeShape.rect,
          hasExplicitDefinition: true,
        ),
      );
    }

    for (final line in rawLines) {
      if (currentEntity != null) {
        if (line == '}') {
          currentEntity = null;
        } else if (line.isNotEmpty) {
          (attrsByEntity[currentEntity] ??= []).add(line);
        }
        continue;
      }

      final entityBlock = RegExp(r'^([a-zA-Z0-9_.-]+)\s*\{$').firstMatch(line);
      if (entityBlock != null) {
        currentEntity = entityBlock.group(1)!;
        ensureEntity(currentEntity);
        continue;
      }

      // ENTITY_A ||--o{ ENTITY_B : "places"
      final relMatch = RegExp(
        r'^([a-zA-Z0-9_.-]+)\s+([|o}\]{]+(?:--|\.\.)[|o{\[]+)\s+([a-zA-Z0-9_.-]+)\s*:\s*(.+)$',
      ).firstMatch(line);
      if (relMatch != null) {
        final left = relMatch.group(1)!;
        final conn = relMatch.group(2)!;
        final right = relMatch.group(3)!;
        final label = _cleanLabel(relMatch.group(4)!);
        ensureEntity(left);
        ensureEntity(right);
        edges.add(
          MermaidEdge(
            from: left,
            to: right,
            label: label,
            style: conn.contains('..')
                ? MermaidEdgeStyle.dashed
                : MermaidEdgeStyle.solid,
            hasArrowStart: false,
            hasArrowEnd: true,
          ),
        );
      }
    }

    for (final entry in attrsByEntity.entries) {
      final node = nodes[entry.key];
      if (node != null && entry.value.isNotEmpty) {
        final preview = entry.value.take(6).join('\n');
        final extra = entry.value.length > 6
            ? '\n(+${entry.value.length - 6} trường)'
            : '';
        node.label = '${entry.key}\n────────\n$preview$extra';
      }
    }

    return MermaidDiagram(
      type: MermaidDiagramType.erDiagram,
      headerLabel: 'ER DIAGRAM',
      title: title,
      direction: MermaidDirection.leftRight,
      nodes: nodes.values.toList(),
      edges: edges,
    );
  }

  // ---------------- PIE CHART ----------------

  static MermaidDiagram _parsePie(
    String firstLine,
    List<String> rawLines, {
    required String title,
  }) {
    final showData = RegExp(r'\bshowData\b', caseSensitive: false).hasMatch(firstLine);
    var effectiveTitle = title;
    final headerTitle = RegExp(
      r'\btitle\s+(.+)$',
      caseSensitive: false,
    ).firstMatch(firstLine);
    if (headerTitle != null && effectiveTitle.isEmpty) {
      effectiveTitle = _cleanLabel(headerTitle.group(1)!);
    }

    final slices = <MermaidPieSlice>[];
    for (final line in rawLines) {
      if (line.toLowerCase().startsWith('title ')) {
        if (effectiveTitle.isEmpty) {
          effectiveTitle = _cleanLabel(line.substring(6));
        }
        continue;
      }
      final sliceMatch = RegExp(r'^"([^"]+)"\s*:\s*([0-9]+(?:\.[0-9]+)?)$').firstMatch(line);
      if (sliceMatch != null) {
        final val = double.tryParse(sliceMatch.group(2)!);
        if (val != null && val > 0) {
          slices.add(
            MermaidPieSlice(label: _cleanLabel(sliceMatch.group(1)!), value: val),
          );
        }
      }
    }

    return MermaidDiagram(
      type: MermaidDiagramType.pie,
      headerLabel: 'PIE CHART',
      title: effectiveTitle,
      pieSlices: slices,
      pieShowData: showData,
    );
  }

  static String _unquote(String text) {
    var t = text.trim();
    if (t.length >= 2) {
      if ((t.startsWith('"') && t.endsWith('"')) ||
          (t.startsWith("'") && t.endsWith("'"))) {
        t = t.substring(1, t.length - 1);
      } else if (t.startsWith('"`') && t.endsWith('`"') && t.length >= 4) {
        t = t.substring(2, t.length - 2);
      }
    }
    return t;
  }

  static String _cleanLabel(String raw) {
    var t = _unquote(raw.trim());
    t = t.replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n');
    t = t.replaceAll(r'\n', '\n');
    t = t.replaceAll('&amp;', '&').replaceAll('&lt;', '<').replaceAll('&gt;', '>');
    t = t.replaceAll('&quot;', '"');
    return t.trim();
  }
}

class _ParsedNodeToken {
  const _ParsedNodeToken({
    required this.id,
    required this.label,
    required this.shape,
    required this.hasExplicitShape,
  });

  final String id;
  final String label;
  final MermaidNodeShape shape;
  final bool hasExplicitShape;
}

class _ParsedEdgeOp {
  const _ParsedEdgeOp({
    required this.label,
    required this.style,
    this.hasArrowStart = false,
    this.hasArrowEnd = true,
  });

  final String label;
  final MermaidEdgeStyle style;
  final bool hasArrowStart;
  final bool hasArrowEnd;
}

/// Thuật toán bố trí đồ thị phân tầng (Sugiyama-style) hỗ trợ chu trình và subgraph.
class MermaidGraphLayout {
  const MermaidGraphLayout({
    required this.width,
    required this.height,
    required this.nodeBoxes,
    required this.subgraphBoxes,
    required this.edgeRoutes,
  });

  final double width;
  final double height;
  final Map<String, MermaidNodeBox> nodeBoxes;
  final List<MermaidSubgraphBox> subgraphBoxes;
  final List<MermaidEdgeRoute> edgeRoutes;
}

class MermaidNodeBox {
  const MermaidNodeBox({
    required this.node,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    required this.layer,
  });

  final MermaidNode node;
  final double x;
  final double y;
  final double width;
  final double height;
  final int layer;

  double get centerX => x + width / 2;
  double get centerY => y + height / 2;
  double get right => x + width;
  double get bottom => y + height;
}

class MermaidSubgraphBox {
  const MermaidSubgraphBox({
    required this.subgraph,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
  });

  final MermaidSubgraph subgraph;
  final double x;
  final double y;
  final double width;
  final double height;
}

class MermaidEdgeRoute {
  const MermaidEdgeRoute({
    required this.edge,
    required this.isBackEdge,
    required this.isSelfLoop,
    required this.parallelIndex,
    required this.parallelCount,
  });

  final MermaidEdge edge;
  final bool isBackEdge;
  final bool isSelfLoop;
  final int parallelIndex;
  final int parallelCount;
}

/// Bộ tính tọa độ thuần Dart (độc lập với Flutter UI để dễ test và tái sử dụng).
class MermaidLayoutEngine {
  const MermaidLayoutEngine._();

  static MermaidGraphLayout computeGraphLayout(
    MermaidDiagram diagram, {
    required ({double width, double height}) Function(MermaidNode node)
        measureNode,
  }) {
    final nodes = diagram.nodes;
    if (nodes.isEmpty) {
      return const MermaidGraphLayout(
        width: 0,
        height: 0,
        nodeBoxes: {},
        subgraphBoxes: [],
        edgeRoutes: [],
      );
    }

    final nodeMap = {for (final n in nodes) n.id: n};
    final outAdj = <String, List<String>>{for (final n in nodes) n.id: []};
    for (final e in diagram.edges) {
      if (nodeMap.containsKey(e.from) && nodeMap.containsKey(e.to)) {
        outAdj[e.from]!.add(e.to);
      }
    }

    // 1. Phát hiện cạnh ngược (back-edge) bằng DFS để đồ thị có chu trình không bị treo
    final visitState = <String, int>{}; // 0: chưa thăm, 1: đang thăm, 2: xong
    final backEdgeFlags = <int>{};

    void dfs(String id) {
      visitState[id] = 1;
      for (int i = 0; i < diagram.edges.length; i++) {
        final e = diagram.edges[i];
        if (e.from != id || !nodeMap.containsKey(e.to)) continue;
        if (e.from == e.to) {
          backEdgeFlags.add(i);
          continue;
        }
        final st = visitState[e.to] ?? 0;
        if (st == 1) {
          backEdgeFlags.add(i);
        } else if (st == 0) {
          dfs(e.to);
        }
      }
      visitState[id] = 2;
    }

    for (final n in nodes) {
      if ((visitState[n.id] ?? 0) == 0) {
        dfs(n.id);
      }
    }

    // 2. Gán tầng (layer) trên đồ thị phi chu trình (DAG)
    final dagOut = <String, List<String>>{for (final n in nodes) n.id: []};
    final inDegree = <String, int>{for (final n in nodes) n.id: 0};
    for (int i = 0; i < diagram.edges.length; i++) {
      if (backEdgeFlags.contains(i)) continue;
      final e = diagram.edges[i];
      if (!nodeMap.containsKey(e.from) || !nodeMap.containsKey(e.to)) continue;
      dagOut[e.from]!.add(e.to);
      inDegree[e.to] = (inDegree[e.to] ?? 0) + 1;
    }

    final layerOf = <String, int>{for (final n in nodes) n.id: 0};
    final queue = <String>[
      for (final n in nodes)
        if ((inDegree[n.id] ?? 0) == 0) n.id,
    ];
    int head = 0;
    while (head < queue.length) {
      final u = queue[head++];
      final uLayer = layerOf[u] ?? 0;
      for (final v in dagOut[u]!) {
        layerOf[v] = math.max(layerOf[v] ?? 0, uLayer + 1);
        inDegree[v] = (inDegree[v] ?? 1) - 1;
        if (inDegree[v] == 0) {
          queue.add(v);
        }
      }
    }

    final maxLayer = layerOf.values.fold<int>(0, math.max);
    final layers = List.generate(maxLayer + 1, (_) => <String>[]);
    for (final n in nodes) {
      layers[layerOf[n.id] ?? 0].add(n.id);
    }

    // 3. Giảm cắt chéo bằng Barycenter Heuristic (3 lượt xuôi-ngược)
    final dagIn = <String, List<String>>{for (final n in nodes) n.id: []};
    for (final entry in dagOut.entries) {
      for (final v in entry.value) {
        dagIn[v]!.add(entry.key);
      }
    }

    final indexInOrder = {
      for (int i = 0; i < nodes.length; i++) nodes[i].id: i.toDouble(),
    };
    for (int pass = 0; pass < 3; pass++) {
      // Xuôi theo tầng
      for (int l = 1; l < layers.length; l++) {
        final prevPos = <String, int>{};
        for (int i = 0; i < layers[l - 1].length; i++) {
          prevPos[layers[l - 1][i]] = i;
        }
        layers[l].sort((a, b) {
          final avgA = _barycenter(dagIn[a]!, prevPos) ?? indexInOrder[a]!;
          final avgB = _barycenter(dagIn[b]!, prevPos) ?? indexInOrder[b]!;
          return avgA.compareTo(avgB);
        });
      }
      // Ngược lại
      for (int l = layers.length - 2; l >= 0; l--) {
        final nextPos = <String, int>{};
        for (int i = 0; i < layers[l + 1].length; i++) {
          nextPos[layers[l + 1][i]] = i;
        }
        layers[l].sort((a, b) {
          final avgA = _barycenter(dagOut[a]!, nextPos) ?? indexInOrder[a]!;
          final avgB = _barycenter(dagOut[b]!, nextPos) ?? indexInOrder[b]!;
          return avgA.compareTo(avgB);
        });
      }
    }

    // Đảo chiều nếu BT hoặc RL
    final orderedLayers =
        (diagram.direction == MermaidDirection.bottomUp ||
                diagram.direction == MermaidDirection.rightLeft)
            ? layers.reversed.toList()
            : layers;

    // 4. Đo kích thước từng nút và tính tọa độ
    final sizes = <String, ({double width, double height})>{
      for (final n in nodes) n.id: measureNode(n),
    };

    const double padding = 24.0;
    const double layerGap = 54.0;
    const double siblingGap = 28.0;
    final hasSubgraphs = diagram.subgraphs.isNotEmpty;
    final extraSgGap = hasSubgraphs ? 18.0 : 0.0;

    final isHorizontal = diagram.direction.isHorizontal;
    final nodeBoxes = <String, MermaidNodeBox>{};

    // Kích thước lớn nhất theo trục chính của mỗi tầng
    final layerPrimaryMax = <double>[];
    final layerSecondaryTotal = <double>[];

    for (final layerNodes in orderedLayers) {
      double pMax = 0;
      double sTotal = 0;
      for (int i = 0; i < layerNodes.length; i++) {
        final sz = sizes[layerNodes[i]]!;
        final p = isHorizontal ? sz.width : sz.height;
        final s = isHorizontal ? sz.height : sz.width;
        if (p > pMax) pMax = p;
        sTotal += s;
        if (i > 0) sTotal += siblingGap + extraSgGap;
      }
      layerPrimaryMax.add(pMax);
      layerSecondaryTotal.add(sTotal);
    }

    final maxSecondarySpan = layerSecondaryTotal.fold<double>(0, math.max);
    final totalPrimarySpan = layerPrimaryMax.fold<double>(0, (a, b) => a + b) +
        math.max(0, orderedLayers.length - 1) * (layerGap + extraSgGap);

    final topMargin = padding + (hasSubgraphs ? 26.0 : 0.0);
    double primaryCursor = isHorizontal ? padding : topMargin;

    for (int l = 0; l < orderedLayers.length; l++) {
      final layerNodes = orderedLayers[l];
      final span = layerSecondaryTotal[l];
      double secondaryCursor =
          padding + math.max(0, (maxSecondarySpan - span) / 2);

      for (int i = 0; i < layerNodes.length; i++) {
        final id = layerNodes[i];
        final sz = sizes[id]!;
        final node = nodeMap[id]!;
        final x = isHorizontal
            ? primaryCursor + (layerPrimaryMax[l] - sz.width) / 2
            : secondaryCursor;
        final y = isHorizontal
            ? secondaryCursor
            : primaryCursor + (layerPrimaryMax[l] - sz.height) / 2;

        nodeBoxes[id] = MermaidNodeBox(
          node: node,
          x: x,
          y: y,
          width: sz.width,
          height: sz.height,
          layer: l,
        );
        secondaryCursor +=
            (isHorizontal ? sz.height : sz.width) + siblingGap + extraSgGap;
      }

      primaryCursor += layerPrimaryMax[l] + layerGap + extraSgGap;
    }

    // 5. Tính khung bao cho các Subgraph (từ trong ra ngoài)
    final subgraphBoxes = <MermaidSubgraphBox>[];
    final sgBoundsMap = <String, ({double x, double y, double r, double b})>{};

    // Duyệt ngược để subgraph con có bounding box trước subgraph cha
    for (final sg in diagram.subgraphs.reversed) {
      double minX = double.infinity;
      double minY = double.infinity;
      double maxR = -double.infinity;
      double maxB = -double.infinity;

      for (final nodeId in sg.nodeIds) {
        final box = nodeBoxes[nodeId];
        if (box == null) continue;
        minX = math.min(minX, box.x);
        minY = math.min(minY, box.y);
        maxR = math.max(maxR, box.right);
        maxB = math.max(maxB, box.bottom);
      }

      for (final childSg in diagram.subgraphs) {
        if (childSg.parentId == sg.id && sgBoundsMap.containsKey(childSg.id)) {
          final cb = sgBoundsMap[childSg.id]!;
          minX = math.min(minX, cb.x);
          minY = math.min(minY, cb.y);
          maxR = math.max(maxR, cb.r);
          maxB = math.max(maxB, cb.b);
        }
      }

      if (minX.isFinite) {
        const double sgPadX = 14.0;
        const double sgPadTop = 30.0;
        const double sgPadBottom = 14.0;
        final rect = (
          x: minX - sgPadX,
          y: minY - sgPadTop,
          r: maxR + sgPadX,
          b: maxB + sgPadBottom,
        );
        sgBoundsMap[sg.id] = rect;
        subgraphBoxes.add(
          MermaidSubgraphBox(
            subgraph: sg,
            x: rect.x,
            y: rect.y,
            width: rect.r - rect.x,
            height: rect.b - rect.y,
          ),
        );
      }
    }

    // Giữ thứ tự vẽ từ ngoài vào trong
    final orderedSubgraphs = subgraphBoxes.reversed.toList();

    // Dịch toàn bộ tọa độ nếu subgraph mở rộng ra lề âm
    double minCanvasX = padding;
    double minCanvasY = padding;
    double maxCanvasX =
        (isHorizontal ? totalPrimarySpan : maxSecondarySpan) + padding;
    double maxCanvasY =
        (isHorizontal ? maxSecondarySpan : totalPrimarySpan) + padding;

    for (final box in nodeBoxes.values) {
      minCanvasX = math.min(minCanvasX, box.x);
      minCanvasY = math.min(minCanvasY, box.y);
      maxCanvasX = math.max(maxCanvasX, box.right);
      maxCanvasY = math.max(maxCanvasY, box.bottom);
    }
    for (final sg in orderedSubgraphs) {
      minCanvasX = math.min(minCanvasX, sg.x);
      minCanvasY = math.min(minCanvasY, sg.y);
      maxCanvasX = math.max(maxCanvasX, sg.x + sg.width);
      maxCanvasY = math.max(maxCanvasY, sg.y + sg.height);
    }

    final shiftX = minCanvasX < padding ? (padding - minCanvasX) : 0.0;
    final shiftY = minCanvasY < padding ? (padding - minCanvasY) : 0.0;
    if (shiftX > 0 || shiftY > 0) {
      for (final id in nodeBoxes.keys.toList()) {
        final b = nodeBoxes[id]!;
        nodeBoxes[id] = MermaidNodeBox(
          node: b.node,
          x: b.x + shiftX,
          y: b.y + shiftY,
          width: b.width,
          height: b.height,
          layer: b.layer,
        );
      }
      for (int i = 0; i < orderedSubgraphs.length; i++) {
        final s = orderedSubgraphs[i];
        orderedSubgraphs[i] = MermaidSubgraphBox(
          subgraph: s.subgraph,
          x: s.x + shiftX,
          y: s.y + shiftY,
          width: s.width,
          height: s.height,
        );
      }
    }

    final finalWidth = (maxCanvasX + shiftX + padding).clamp(160.0, 6000.0);
    final finalHeight = (maxCanvasY + shiftY + padding).clamp(100.0, 6000.0);

    // 6. Tính chỉ số cạnh song song cùng cặp nút
    final pairCounts = <String, int>{};
    final pairRunning = <String, int>{};
    for (final e in diagram.edges) {
      final key = '${e.from}\u0000${e.to}';
      pairCounts[key] = (pairCounts[key] ?? 0) + 1;
    }

    final edgeRoutes = <MermaidEdgeRoute>[];
    for (int i = 0; i < diagram.edges.length; i++) {
      final e = diagram.edges[i];
      if (!nodeBoxes.containsKey(e.from) || !nodeBoxes.containsKey(e.to)) {
        continue;
      }
      final key = '${e.from}\u0000${e.to}';
      final idx = pairRunning[key] ?? 0;
      pairRunning[key] = idx + 1;
      final isSelf = e.from == e.to;
      final isBack =
          !isSelf &&
          (backEdgeFlags.contains(i) ||
              nodeBoxes[e.from]!.layer > nodeBoxes[e.to]!.layer);
      edgeRoutes.add(
        MermaidEdgeRoute(
          edge: e,
          isBackEdge: isBack,
          isSelfLoop: isSelf,
          parallelIndex: idx,
          parallelCount: pairCounts[key] ?? 1,
        ),
      );
    }

    return MermaidGraphLayout(
      width: finalWidth,
      height: finalHeight,
      nodeBoxes: nodeBoxes,
      subgraphBoxes: orderedSubgraphs,
      edgeRoutes: edgeRoutes,
    );
  }

  static double? _barycenter(List<String> neighbors, Map<String, int> posMap) {
    if (neighbors.isEmpty) return null;
    double sum = 0;
    int count = 0;
    for (final n in neighbors) {
      final p = posMap[n];
      if (p != null) {
        sum += p;
        count++;
      }
    }
    return count == 0 ? null : sum / count;
  }
}
