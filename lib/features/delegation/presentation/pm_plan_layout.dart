import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals, setEquals;
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';

const _width = 292.0;
const _height = 152.0;
const _gap = 104.0;
const _bendInset = 20.0;
const _turnSpan = 14.0;
const _rowGap = 36.0;
const _margin = 24.0;
const _trackGap = 16.0;

typedef PmPlanEdge = ({
  String? from,
  String? to,
  Offset start,
  Offset end,
  ({double exitX, double y, double entryX})? track,
  bool replacement,
});

/// A null source is the goal. A null destination is the verification step.
typedef _Link = ({String? from, String? to});

class PmPlanLayout {
  PmPlanLayout._(
    this.size,
    this.goal,
    this.verify,
    this.nodes,
    this.edges,
    this.waveCount,
  );

  final Size size;
  final Rect goal;
  final Rect verify;
  final Map<String, Rect> nodes;
  final List<PmPlanEdge> edges;
  final int waveCount;

  /// Follow only incoming links. A historical card shares its successor's
  /// route from the goal, including the dashed links in the replacement chain.
  Set<PmPlanEdge> pathTo(String? taskId, {bool goal = false}) {
    if (goal) return edges.where((edge) => edge.from == null).toSet();
    final incoming = <String?, List<PmPlanEdge>>{};
    final successors = <String, String>{};
    for (final edge in edges) {
      (incoming[edge.to] ??= []).add(edge);
      if (edge.replacement) successors[edge.from!] = edge.to!;
    }
    final selected = <PmPlanEdge>{};
    final visited = <String?>{};
    final pending = <String?>[taskId];
    while (pending.isNotEmpty) {
      final id = pending.removeLast();
      if (!visited.add(id)) continue;
      final successor = successors[id];
      if (successor != null) pending.add(successor);
      for (final edge in incoming[id] ?? const <PmPlanEdge>[]) {
        selected.add(edge);
        // null on the source side means Goal, not Verify.
        if (edge.from != null) pending.add(edge.from);
      }
    }
    return selected;
  }

  factory PmPlanLayout(PmPlan plan, List<PmEvent> events) {
    final tasks = {for (final t in plan.tasks) t.id: t};
    // The server rewrites dependsOn when replacing a task. Only the event
    // links the old id to its successor, which may be in a different wave.
    final previous = <String, String>{};
    final replaced = <String>{};
    for (final event in events) {
      if (event.kind != 'task_superseded' || event.planId != plan.planId) {
        continue;
      }
      final old = event.planTaskId;
      final next = event.payload['replacementPlanTaskId'];
      if (next is String &&
          tasks.containsKey(next) &&
          tasks[old]?.status == 'superseded' &&
          old != next &&
          !previous.containsKey(next) &&
          replaced.add(old)) {
        previous[next] = old;
      }
    }

    // Keep each chain directly below the current task. An old card without
    // an event remains visible, but cannot create a spurious path to Verify.
    final columns = <int, List<String>>{};
    final placed = <String>{};
    void addChain(PmPlanTask task) {
      String? id = task.id;
      while (id != null && placed.add(id)) {
        (columns[task.wave] ??= []).add(id);
        id = previous[id];
      }
    }

    final active = plan.tasks.where((t) => t.status != 'superseded');
    active.forEach(addChain);
    for (final task in plan.tasks) {
      if (task.status == 'superseded' && !replaced.contains(task.id)) {
        addChain(task);
      }
    }
    // Keep all cards accessible even for an inconsistent event history.
    if (placed.length != tasks.length) plan.tasks.forEach(addChain);
    final waves = columns.keys.toList()..sort();
    final col = <String, int>{
      for (var i = 0; i < waves.length; i++)
        for (final id in columns[waves[i]]!) id: i + 1,
    };
    final last = waves.length + 1;
    final rows = columns.values.fold(1, (n, ids) => math.max(n, ids.length));
    final bodyHeight = math.max(312.0, rows * (_height + _rowGap) - _rowGap);
    final centerY = <String?, double>{null: bodyHeight / 2};
    for (final ids in columns.values) {
      for (var i = 0; i < ids.length; i++) {
        centerY[ids[i]] =
            bodyHeight / 2 + (i - (ids.length - 1) / 2) * (_height + _rowGap);
      }
    }

    final used = <String>{};
    final links = <_Link>[];
    for (final task in active) {
      if (task.dependsOn.isEmpty) links.add((from: null, to: task.id));
      for (final dep in task.dependsOn.toSet()) {
        if (!col.containsKey(dep) || tasks[dep]?.status == 'superseded') {
          continue;
        }
        links.add((from: dep, to: task.id));
        used.add(dep);
      }
    }
    for (final task in active) {
      if (!used.contains(task.id)) links.add((from: task.id, to: null));
    }

    // Long links turn only in the two column gaps. Share a horizontal
    // track per source outside the rows, including early leaves → Verify.
    final tracks = <String?, double>{};
    var top = 0.0;
    var bottom = bodyHeight;
    bool skipsColumn(_Link l) => (col[l.to] ?? last) - (col[l.from] ?? 0) > 1;
    final longLinks = links.where(skipsColumn).toList()
      ..sort((a, b) => (col[b.from] ?? 0).compareTo(col[a.from] ?? 0));
    final exits = <int, Set<double>>{};
    final entries = <int, Set<double>>{};
    for (final link in longLinks) {
      final lane = tracks.putIfAbsent(link.from, () {
        if (centerY[link.from]! < bodyHeight / 2) return top -= _trackGap;
        return bottom += _trackGap;
      });
      (exits[col[link.from] ?? 0] ??= {}).add(lane);
      (entries[col[link.to] ?? last] ??= {}).add(lane);
    }
    // Reserve opposite sides of each gap for leaving and arriving tracks.
    double turn(Set<double> lanes, double y) => lanes.length == 1
        ? _turnSpan / 2
        : lanes.toList().indexOf(y) * _turnSpan / (lanes.length - 1);

    final dy = _margin - top;
    Rect rect(int column, String? id) => Rect.fromLTWH(
      _margin + column * (_width + _gap),
      dy + centerY[id]! - _height / 2,
      _width,
      _height,
    );
    final goal = rect(0, null);
    final verify = rect(last, null);
    final nodes = {for (final id in col.keys) id: rect(col[id]!, id)};

    // Spread incoming and outgoing arrows in the same order as their
    // neighbours so that unrelated links do not merge at a card's border.
    double? track(_Link link) => skipsColumn(link) ? tracks[link.from] : null;
    final incoming = <String?, Set<double>>{};
    final outgoing = <String?, Set<double>>{};
    for (final link in links) {
      (outgoing[link.from] ??= {}).add(track(link) ?? centerY[link.to]!);
      (incoming[link.to] ??= {}).add(track(link) ?? centerY[link.from]!);
    }
    double port(Set<double> targets, double y) {
      final index = targets.where((v) => v < y).length;
      return (index - (targets.length - 1) / 2) *
          math.min(18.0, 112 / targets.length);
    }

    final edges = <PmPlanEdge>[];
    for (final link in links) {
      final from = nodes[link.from] ?? goal;
      final to = nodes[link.to] ?? verify;
      final lane = track(link);
      edges.add((
        from: link.from,
        to: link.to,
        start: from.centerRight.translate(
          0,
          port(outgoing[link.from]!, lane ?? centerY[link.to]!),
        ),
        end: to.centerLeft.translate(
          0,
          port(incoming[link.to]!, lane ?? centerY[link.from]!),
        ),
        track: lane == null
            ? null
            : (
                exitX:
                    from.right +
                    _bendInset +
                    turn(exits[col[link.from] ?? 0]!, lane),
                y: dy + lane,
                entryX:
                    to.left -
                    _bendInset -
                    _turnSpan +
                    turn(entries[col[link.to] ?? last]!, lane),
              ),
        replacement: false,
      ));
    }
    for (final entry in previous.entries) {
      edges.add((
        from: entry.value,
        to: entry.key,
        start: nodes[entry.value]!.topCenter,
        end: nodes[entry.key]!.bottomCenter,
        track: null,
        replacement: true,
      ));
    }
    return PmPlanLayout._(
      Size(verify.right + _margin, bottom + dy + _margin),
      goal,
      verify,
      nodes,
      edges,
      waves.length,
    );
  }
}

class PmPlanEdgePainter extends CustomPainter {
  const PmPlanEdgePainter({
    required this.edges,
    required this.color,
    required this.replacementColor,
    required this.background,
    required this.highlight,
    required this.highlighted,
  });

  final List<PmPlanEdge> edges;
  final Color color;
  final Color replacementColor;
  final Color background;
  final Color highlight;
  final Set<PmPlanEdge> highlighted;

  @override
  void paint(Canvas canvas, Size size) {
    if (highlighted.isEmpty) {
      _drawEdges(canvas, edges, color, replacementColor, 2.2);
      return;
    }
    _drawEdges(
      canvas,
      edges.where((edge) => !highlighted.contains(edge)),
      Color.lerp(background, color, 0.55)!,
      Color.lerp(background, replacementColor, 0.55)!,
      2.2,
    );
    // Draw last to keep the selected branch on top at crossings.
    _drawEdges(canvas, highlighted, highlight, highlight, 4);
  }

  void _drawEdges(
    Canvas canvas,
    Iterable<PmPlanEdge> group,
    Color line,
    Color replacement,
    double width,
  ) {
    final stroke = Paint()
      ..strokeWidth = width
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    final fill = Paint();
    // Each shared branch is one path. A narrow border separates crossings
    // between unrelated paths without cutting the branch at its own forks.
    final paths = <Offset, Path>{};
    for (final edge in group) {
      final start = edge.start;
      final end = edge.end;
      stroke.color = edge.replacement ? replacement : line;
      if (edge.replacement) {
        for (var y = start.dy; y > end.dy + 8; y -= 10) {
          canvas.drawLine(Offset(start.dx, y), Offset(start.dx, y - 5), stroke);
        }
      } else {
        final path = paths.putIfAbsent(start, Path.new)
          ..moveTo(start.dx, start.dy);
        final track = edge.track;
        if (track == null) {
          final mid = (start.dx + end.dx) / 2;
          const stub = _bendInset + _turnSpan;
          path
            ..lineTo(start.dx + stub, start.dy)
            ..cubicTo(mid, start.dy, mid, end.dy, end.dx - stub, end.dy)
            ..lineTo(end.dx - 9, end.dy);
        } else {
          void bend(double x, double y, double targetY) {
            final r = targetY > y ? 10.0 : -10.0;
            path
              ..lineTo(x - 10, y)
              ..quadraticBezierTo(x, y, x, y + r)
              ..lineTo(x, targetY - r)
              ..quadraticBezierTo(x, targetY, x + 10, targetY);
          }

          bend(track.exitX, start.dy, track.y);
          bend(track.entryX, track.y, end.dy);
          path.lineTo(end.dx - 9, end.dy);
        }
      }
      final base =
          end + (edge.replacement ? const Offset(0, 10) : const Offset(-10, 0));
      final wing = edge.replacement ? const Offset(5, 0) : const Offset(0, 5);
      canvas.drawPath(
        Path()..addPolygon([end, base + wing, base - wing], true),
        fill..color = stroke.color,
      );
    }
    final border = Paint()
      ..color = background
      ..style = PaintingStyle.stroke
      ..strokeWidth = 7;
    stroke.color = line;
    for (final path in paths.values) {
      canvas.drawPath(path, border);
      canvas.drawPath(path, stroke);
    }
  }

  @override
  bool shouldRepaint(covariant PmPlanEdgePainter oldDelegate) =>
      oldDelegate.highlight != highlight ||
      !setEquals(oldDelegate.highlighted, highlighted) ||
      oldDelegate.color != color ||
      oldDelegate.background != background ||
      oldDelegate.replacementColor != replacementColor ||
      !listEquals(oldDelegate.edges, edges);
}
