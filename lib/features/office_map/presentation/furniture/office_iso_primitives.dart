import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

/// Hàm chiếu toạ độ lưới 3D `(gx, gy, gz)` sang toạ độ màn hình 2D.
typedef IsoProject = Offset Function(double gx, double gy, [double gz]);

/// Bộ 3 sắc độ cố định cho một vật liệu isometric dưới nguồn sáng từ trên-trái:
/// [top] sáng nhất (mặt trên), [left] trung bình (mặt trái), [right] tối nhất (mặt phải).
@immutable
class IsoMaterial {
  const IsoMaterial({
    required this.top,
    required this.left,
    required this.right,
  });

  final Color top;
  final Color left;
  final Color right;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is IsoMaterial &&
          other.top == top &&
          other.left == left &&
          other.right == right;

  @override
  int get hashCode => Object.hash(top, left, right);
}

/// Một đỉnh 3D trong không gian lưới isometric.
typedef IsoPoint3 = ({double x, double y, double z});

/// Các hàm dựng hình vector isometric dùng chung cho thư viện nội thất.
///
/// Toàn bộ hình học đi qua hàm chiếu [project] nên độc lập với lớp projection cụ thể,
/// đồng thời tái sử dụng bộ [Paint] nội bộ để giảm cấp phát khi vẽ nhiều vật thể.
class OfficeIsoPrimitives {
  OfficeIsoPrimitives({required this.project});

  final IsoProject project;

  final Paint _fillPaint = Paint()..style = PaintingStyle.fill;
  final Paint _strokePaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeJoin = StrokeJoin.round
    ..strokeCap = StrokeCap.round;

  /// Tạo đường dẫn tứ giác khép kín từ 4 điểm màn hình.
  Path quadPath(Offset p0, Offset p1, Offset p2, Offset p3) => Path()
    ..moveTo(p0.dx, p0.dy)
    ..lineTo(p1.dx, p1.dy)
    ..lineTo(p2.dx, p2.dy)
    ..lineTo(p3.dx, p3.dy)
    ..close();

  /// Tạo đường dẫn hình chữ nhật phẳng nằm ngang tại cao độ [z].
  Path floorRectPath(Rect rect, {double z = 0}) => quadPath(
    project(rect.left, rect.top, z),
    project(rect.right, rect.top, z),
    project(rect.right, rect.bottom, z),
    project(rect.left, rect.bottom, z),
  );

  /// Vẽ một tứ giác 3D bất kỳ (dùng cho mặt phẳng nghiêng, màn hình, họa tiết tường).
  void drawQuad3D(
    Canvas canvas,
    IsoPoint3 p0,
    IsoPoint3 p1,
    IsoPoint3 p2,
    IsoPoint3 p3, {
    required Color fill,
    Color? stroke,
    double strokeWidth = 0.75,
  }) {
    final path = quadPath(
      project(p0.x, p0.y, p0.z),
      project(p1.x, p1.y, p1.z),
      project(p2.x, p2.y, p2.z),
      project(p3.x, p3.y, p3.z),
    );
    _fillPaint.color = fill;
    canvas.drawPath(path, _fillPaint);
    if (stroke != null) {
      _strokePaint
        ..color = stroke
        ..strokeWidth = strokeWidth;
      canvas.drawPath(path, _strokePaint);
    }
  }

  /// Vẽ một đa giác 3D tổng quát.
  void drawPolygon3D(
    Canvas canvas,
    List<IsoPoint3> points, {
    required Color fill,
    Color? stroke,
    double strokeWidth = 0.75,
  }) {
    if (points.length < 3) return;
    final path = Path();
    final first = project(points.first.x, points.first.y, points.first.z);
    path.moveTo(first.dx, first.dy);
    for (var i = 1; i < points.length; i++) {
      final p = project(points[i].x, points[i].y, points[i].z);
      path.lineTo(p.dx, p.dy);
    }
    path.close();
    _fillPaint.color = fill;
    canvas.drawPath(path, _fillPaint);
    if (stroke != null) {
      _strokePaint
        ..color = stroke
        ..strokeWidth = strokeWidth;
      canvas.drawPath(path, _strokePaint);
    }
  }

  /// Vẽ mặt phẳng hình chữ nhật ngang trên cao độ [z].
  void drawFloorRect(
    Canvas canvas,
    Rect rect, {
    double z = 0,
    required Color fill,
    Color? stroke,
    double strokeWidth = 0.75,
  }) {
    final path = floorRectPath(rect, z: z);
    _fillPaint.color = fill;
    canvas.drawPath(path, _fillPaint);
    if (stroke != null) {
      _strokePaint
        ..color = stroke
        ..strokeWidth = strokeWidth;
      canvas.drawPath(path, _strokePaint);
    }
  }

  /// Vẽ một dải đứng nối hai điểm sàn [a] → [b] từ [bottomZ] đến [topZ].
  void drawVerticalQuad(
    Canvas canvas,
    Offset a,
    Offset b,
    double bottomZ,
    double topZ, {
    required Color fill,
    Color? stroke,
    double strokeWidth = 0.75,
  }) {
    final path = quadPath(
      project(a.dx, a.dy, bottomZ),
      project(b.dx, b.dy, bottomZ),
      project(b.dx, b.dy, topZ),
      project(a.dx, a.dy, topZ),
    );
    _fillPaint.color = fill;
    canvas.drawPath(path, _fillPaint);
    if (stroke != null) {
      _strokePaint
        ..color = stroke
        ..strokeWidth = strokeWidth;
      canvas.drawPath(path, _strokePaint);
    }
  }

  /// Vẽ nét viền mảnh (hairline) giữa hai điểm 3D.
  void drawLine3D(
    Canvas canvas,
    double x0,
    double y0,
    double z0,
    double x1,
    double y1,
    double z1, {
    required Color color,
    double strokeWidth = 0.85,
    StrokeCap strokeCap = StrokeCap.round,
  }) {
    _strokePaint
      ..color = color
      ..strokeWidth = strokeWidth
      ..strokeCap = strokeCap;
    canvas.drawLine(project(x0, y0, z0), project(x1, y1, z1), _strokePaint);
  }

  /// Vẽ nét viền mảnh đi qua một chuỗi điểm 3D (mở hoặc khép kín).
  void drawPolyline3D(
    Canvas canvas,
    List<IsoPoint3> points, {
    required Color color,
    double strokeWidth = 0.85,
    bool close = false,
  }) {
    if (points.length < 2) return;
    final path = Path();
    final first = project(points.first.x, points.first.y, points.first.z);
    path.moveTo(first.dx, first.dy);
    for (var i = 1; i < points.length; i++) {
      final p = project(points[i].x, points[i].y, points[i].z);
      path.lineTo(p.dx, p.dy);
    }
    if (close) path.close();
    _strokePaint
      ..color = color
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;
    canvas.drawPath(path, _strokePaint);
  }

  /// Vẽ khối hộp isometric 3 mặt đổ sáng cố định từ trên-trái:
  /// - Mặt trên (`z = topZ`): sáng nhất ([material.top])
  /// - Mặt trước-trái (`y = rect.bottom`): trung bình ([material.left])
  /// - Mặt trước-phải (`x = rect.right`): tối nhất ([material.right])
  void drawBox(
    Canvas canvas, {
    required Rect rect,
    required double bottomZ,
    required double topZ,
    required IsoMaterial material,
    Color? strokeColor,
    double strokeWidth = 0.75,
    bool drawTop = true,
    bool drawLeft = true,
    bool drawRight = true,
  }) {
    if (drawLeft && topZ > bottomZ) {
      final frontLeft = quadPath(
        project(rect.left, rect.bottom, bottomZ),
        project(rect.right, rect.bottom, bottomZ),
        project(rect.right, rect.bottom, topZ),
        project(rect.left, rect.bottom, topZ),
      );
      _fillPaint.color = material.left;
      canvas.drawPath(frontLeft, _fillPaint);
      if (strokeColor != null) {
        _strokePaint
          ..color = strokeColor
          ..strokeWidth = strokeWidth;
        canvas.drawPath(frontLeft, _strokePaint);
      }
    }

    if (drawRight && topZ > bottomZ) {
      final frontRight = quadPath(
        project(rect.right, rect.top, bottomZ),
        project(rect.right, rect.bottom, bottomZ),
        project(rect.right, rect.bottom, topZ),
        project(rect.right, rect.top, topZ),
      );
      _fillPaint.color = material.right;
      canvas.drawPath(frontRight, _fillPaint);
      if (strokeColor != null) {
        _strokePaint
          ..color = strokeColor
          ..strokeWidth = strokeWidth;
        canvas.drawPath(frontRight, _strokePaint);
      }
    }

    if (drawTop) {
      final topFace = quadPath(
        project(rect.left, rect.top, topZ),
        project(rect.right, rect.top, topZ),
        project(rect.right, rect.bottom, topZ),
        project(rect.left, rect.bottom, topZ),
      );
      _fillPaint.color = material.top;
      canvas.drawPath(topFace, _fillPaint);
      if (strokeColor != null) {
        _strokePaint
          ..color = strokeColor
          ..strokeWidth = strokeWidth;
        canvas.drawPath(topFace, _strokePaint);
      }
    }
  }

  /// Vẽ khối hộp có mặt trên nghiêng với cao độ riêng tại 4 góc trên:
  /// [zTopLeft] tại `(left, top)`, [zTopRight] tại `(right, top)`,
  /// [zBottomRight] tại `(right, bottom)`, [zBottomLeft] tại `(left, bottom)`.
  void drawSlopedBox(
    Canvas canvas, {
    required Rect rect,
    required double bottomZ,
    required double zTopLeft,
    required double zTopRight,
    required double zBottomRight,
    required double zBottomLeft,
    required IsoMaterial material,
    Color? strokeColor,
    double strokeWidth = 0.75,
  }) {
    // Mặt trước-trái (y = rect.bottom)
    drawQuad3D(
      canvas,
      (x: rect.left, y: rect.bottom, z: bottomZ),
      (x: rect.right, y: rect.bottom, z: bottomZ),
      (x: rect.right, y: rect.bottom, z: zBottomRight),
      (x: rect.left, y: rect.bottom, z: zBottomLeft),
      fill: material.left,
      stroke: strokeColor,
      strokeWidth: strokeWidth,
    );
    // Mặt trước-phải (x = rect.right)
    drawQuad3D(
      canvas,
      (x: rect.right, y: rect.top, z: bottomZ),
      (x: rect.right, y: rect.bottom, z: bottomZ),
      (x: rect.right, y: rect.bottom, z: zBottomRight),
      (x: rect.right, y: rect.top, z: zTopRight),
      fill: material.right,
      stroke: strokeColor,
      strokeWidth: strokeWidth,
    );
    // Mặt nghiêng phía trên
    drawQuad3D(
      canvas,
      (x: rect.left, y: rect.top, z: zTopLeft),
      (x: rect.right, y: rect.top, z: zTopRight),
      (x: rect.right, y: rect.bottom, z: zBottomRight),
      (x: rect.left, y: rect.bottom, z: zBottomLeft),
      fill: material.top,
      stroke: strokeColor,
      strokeWidth: strokeWidth,
    );
  }

  /// Tạo đường dẫn elip nằm ngang tại cao độ [z] trong không gian lưới.
  Path isoEllipsePath({
    required double cx,
    required double cy,
    required double rx,
    required double ry,
    double z = 0,
    int segments = 20,
  }) {
    final path = Path();
    for (var i = 0; i < segments; i++) {
      final angle = (i / segments) * math.pi * 2;
      final pt = project(
        cx + rx * math.cos(angle),
        cy + ry * math.sin(angle),
        z,
      );
      if (i == 0) {
        path.moveTo(pt.dx, pt.dy);
      } else {
        path.lineTo(pt.dx, pt.dy);
      }
    }
    path.close();
    return path;
  }

  /// Vẽ elip nằm ngang trên mặt phẳng cao độ [z].
  void drawEllipse(
    Canvas canvas, {
    required double cx,
    required double cy,
    required double rx,
    required double ry,
    double z = 0,
    required Color fill,
    Color? stroke,
    double strokeWidth = 0.75,
    int segments = 20,
  }) {
    final path = isoEllipsePath(
      cx: cx,
      cy: cy,
      rx: rx,
      ry: ry,
      z: z,
      segments: segments,
    );
    _fillPaint.color = fill;
    canvas.drawPath(path, _fillPaint);
    if (stroke != null) {
      _strokePaint
        ..color = stroke
        ..strokeWidth = strokeWidth;
      canvas.drawPath(path, _strokePaint);
    }
  }

  /// Vẽ hình trụ (hoặc hình nón cụt khi [topRx]/[topRy] khác [rx]/[ry])
  /// với mặt thân chia sắc độ trái-sáng / phải-tối theo nguồn sáng từ trên-trái.
  void drawCylinder(
    Canvas canvas, {
    required double cx,
    required double cy,
    required double rx,
    required double ry,
    double? topRx,
    double? topRy,
    required double bottomZ,
    required double topZ,
    required IsoMaterial material,
    Color? strokeColor,
    double strokeWidth = 0.75,
    bool drawTop = true,
    int segments = 20,
  }) {
    final trx = topRx ?? rx;
    final tryR = topRy ?? ry;

    // Phần thân nhìn thấy phía trước chạy từ góc -pi/4 (mép phải) qua +pi/4 (trước)
    // tới +3*pi/4 (mép trái). Chia 2 nửa để đổ sáng mặt trái sáng hơn mặt phải.
    if (topZ > bottomZ) {
      const rightEdge = -math.pi / 4;
      const frontMid = math.pi / 4;
      const leftEdge = 3 * math.pi / 4;
      final halfSteps = math.max(4, segments ~/ 4);

      // Nửa thân trái (đón ánh sáng từ trên-trái)
      final leftBody = _cylinderArcPath(
        cx: cx,
        cy: cy,
        rx: rx,
        ry: ry,
        topRx: trx,
        topRy: tryR,
        bottomZ: bottomZ,
        topZ: topZ,
        startAngle: frontMid,
        endAngle: leftEdge,
        steps: halfSteps,
      );
      _fillPaint.color = material.left;
      canvas.drawPath(leftBody, _fillPaint);

      // Nửa thân phải (vùng tối hơn)
      final rightBody = _cylinderArcPath(
        cx: cx,
        cy: cy,
        rx: rx,
        ry: ry,
        topRx: trx,
        topRy: tryR,
        bottomZ: bottomZ,
        topZ: topZ,
        startAngle: rightEdge,
        endAngle: frontMid,
        steps: halfSteps,
      );
      _fillPaint.color = material.right;
      canvas.drawPath(rightBody, _fillPaint);

      if (strokeColor != null) {
        final fullSilhouette = _cylinderArcPath(
          cx: cx,
          cy: cy,
          rx: rx,
          ry: ry,
          topRx: trx,
          topRy: tryR,
          bottomZ: bottomZ,
          topZ: topZ,
          startAngle: rightEdge,
          endAngle: leftEdge,
          steps: halfSteps * 2,
        );
        _strokePaint
          ..color = strokeColor
          ..strokeWidth = strokeWidth;
        canvas.drawPath(fullSilhouette, _strokePaint);
      }
    }

    if (drawTop && trx > 0 && tryR > 0) {
      drawEllipse(
        canvas,
        cx: cx,
        cy: cy,
        rx: trx,
        ry: tryR,
        z: topZ,
        fill: material.top,
        stroke: strokeColor,
        strokeWidth: strokeWidth,
        segments: segments,
      );
    }
  }

  Path _cylinderArcPath({
    required double cx,
    required double cy,
    required double rx,
    required double ry,
    required double topRx,
    required double topRy,
    required double bottomZ,
    required double topZ,
    required double startAngle,
    required double endAngle,
    required int steps,
  }) {
    final path = Path();
    for (var i = 0; i <= steps; i++) {
      final a = startAngle + (endAngle - startAngle) * (i / steps);
      final pt = project(cx + rx * math.cos(a), cy + ry * math.sin(a), bottomZ);
      if (i == 0) {
        path.moveTo(pt.dx, pt.dy);
      } else {
        path.lineTo(pt.dx, pt.dy);
      }
    }
    for (var i = steps; i >= 0; i--) {
      final a = startAngle + (endAngle - startAngle) * (i / steps);
      final pt = project(
        cx + topRx * math.cos(a),
        cy + topRy * math.sin(a),
        topZ,
      );
      path.lineTo(pt.dx, pt.dy);
    }
    path.close();
    return path;
  }

  /// Vẽ khối tán/cầu isometric 3D hoàn toàn nằm trong hộp bao
  /// `[cx - rx, cx + rx] x [cy - ry, cy + ry] x [cz - rz, cz + rz]`.
  ///
  /// Tạo 3 lớp sắc độ (nền tối, thân giữa, điểm sáng trên-trái) mà không dùng
  /// bán kính pixel cứng, bảo đảm không bao giờ tràn ngoài vùng footprint.
  void drawIsoOrb(
    Canvas canvas, {
    required double cx,
    required double cy,
    required double cz,
    required double rx,
    required double ry,
    required double rz,
    required IsoMaterial material,
    Color? strokeColor,
    double strokeWidth = 0.7,
    int segments = 16,
  }) {
    final outer = _orbPath(
      cx: cx,
      cy: cy,
      cz: cz,
      rx: rx,
      ry: ry,
      rz: rz,
      segments: segments,
    );
    _fillPaint.color = material.right;
    canvas.drawPath(outer, _fillPaint);

    // Lớp sắc độ trung bình lệch nhẹ về phía trên-trái theo nguồn sáng.
    final mid = _orbPath(
      cx: cx - rx * 0.08,
      cy: cy + ry * 0.08,
      cz: cz + rz * 0.09,
      rx: rx * 0.84,
      ry: ry * 0.84,
      rz: rz * 0.82,
      segments: segments,
    );
    _fillPaint.color = material.left;
    canvas.drawPath(mid, _fillPaint);

    // Điểm sáng trên-trái.
    final highlight = _orbPath(
      cx: cx - rx * 0.22,
      cy: cy + ry * 0.22,
      cz: cz + rz * 0.26,
      rx: rx * 0.46,
      ry: ry * 0.46,
      rz: rz * 0.42,
      segments: 12,
    );
    _fillPaint.color = material.top;
    canvas.drawPath(highlight, _fillPaint);

    if (strokeColor != null) {
      _strokePaint
        ..color = strokeColor
        ..strokeWidth = strokeWidth;
      canvas.drawPath(outer, _strokePaint);
    }
  }

  Path _orbPath({
    required double cx,
    required double cy,
    required double cz,
    required double rx,
    required double ry,
    required double rz,
    required int segments,
  }) {
    final path = Path();
    for (var i = 0; i < segments; i++) {
      final a = (i / segments) * math.pi * 2;
      final ca = math.cos(a);
      final sa = math.sin(a);
      // Mọi đỉnh đều thoả mãn |dx| <= rx, |dy| <= ry, |dz| <= rz.
      final pt = project(cx + rx * ca, cy - ry * ca, cz + rz * sa);
      if (i == 0) {
        path.moveTo(pt.dx, pt.dy);
      } else {
        path.lineTo(pt.dx, pt.dy);
      }
    }
    path.close();
    return path;
  }

  /// Vẽ elip nằm trên mặt phẳng thẳng đứng (dọc trục X khi [alongX] là true,
  /// dọc trục Y khi [alongX] là false) — dùng cho mặt đồng hồ treo tường hoặc huy hiệu.
  void drawVerticalEllipse(
    Canvas canvas, {
    required double cx,
    required double cy,
    required double cz,
    required double radiusH,
    required double radiusZ,
    required bool alongX,
    required Color fill,
    Color? stroke,
    double strokeWidth = 0.75,
    int segments = 18,
  }) {
    final path = Path();
    for (var i = 0; i < segments; i++) {
      final a = (i / segments) * math.pi * 2;
      final h = radiusH * math.cos(a);
      final v = radiusZ * math.sin(a);
      final pt = alongX
          ? project(cx + h, cy, cz + v)
          : project(cx, cy + h, cz + v);
      if (i == 0) {
        path.moveTo(pt.dx, pt.dy);
      } else {
        path.lineTo(pt.dx, pt.dy);
      }
    }
    path.close();
    _fillPaint.color = fill;
    canvas.drawPath(path, _fillPaint);
    if (stroke != null) {
      _strokePaint
        ..color = stroke
        ..strokeWidth = strokeWidth;
      canvas.drawPath(path, _strokePaint);
    }
  }

  /// Vẽ bóng tiếp xúc mềm dưới đồ vật hình chữ nhật (đa giác alpha thấp lồng nhau,
  /// không dùng hiệu ứng làm mờ nền). Luôn nằm gọn trong [rect].
  void drawContactShadow(
    Canvas canvas,
    Rect rect, {
    required Color outerColor,
    required Color innerColor,
    double z = 0,
  }) {
    if (outerColor.a > 0) {
      _fillPaint.color = outerColor;
      canvas.drawPath(floorRectPath(rect, z: z), _fillPaint);
    }
    if (innerColor.a > 0) {
      final inset = Rect.fromCenter(
        center: rect.center,
        width: rect.width * 0.84,
        height: rect.height * 0.84,
      );
      _fillPaint.color = innerColor;
      canvas.drawPath(floorRectPath(inset, z: z), _fillPaint);
    }
  }

  /// Vẽ bóng tiếp xúc mềm dạng elip dưới đồ vật tròn/trụ (không dùng hiệu ứng làm mờ nền).
  /// Luôn nằm gọn trong bán kính [rx], [ry].
  void drawEllipseShadow(
    Canvas canvas, {
    required double cx,
    required double cy,
    required double rx,
    required double ry,
    required Color outerColor,
    required Color innerColor,
    double z = 0,
  }) {
    if (outerColor.a > 0) {
      _fillPaint.color = outerColor;
      canvas.drawPath(
        isoEllipsePath(cx: cx, cy: cy, rx: rx, ry: ry, z: z, segments: 18),
        _fillPaint,
      );
    }
    if (innerColor.a > 0) {
      _fillPaint.color = innerColor;
      canvas.drawPath(
        isoEllipsePath(
          cx: cx,
          cy: cy,
          rx: rx * 0.78,
          ry: ry * 0.78,
          z: z,
          segments: 16,
        ),
        _fillPaint,
      );
    }
  }
}
