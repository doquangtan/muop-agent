import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/ai_brand.dart';

/// Biểu tượng nhỏ của hãng AI, vẽ bằng [CustomPainter] (không cần tệp ảnh).
///
/// Đây là bản vẽ ĐƠN GIẢN HÓA gợi hình logo (tia sao của Claude, hoa 6 cánh của OpenAI/Codex, vòm "A" của
/// Antigravity), KHÔNG phải tệp logo chính thức: logo gốc có điều khoản dùng riêng của từng hãng. Có tệp SVG/PNG
/// chính thức thì thay trong [AiBrandIcon] ở một chỗ này.
class AiBrandIcon extends StatelessWidget {
  const AiBrandIcon({
    super.key,
    required this.brand,
    this.size = 14,
    this.color,
  });

  final AiBrand brand;
  final double size;

  /// Mặc định là màu chủ đạo của hãng.
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(painter: _BrandPainter(brand, color ?? brand.color)),
    );
  }
}

class _BrandPainter extends CustomPainter {
  _BrandPainter(this.brand, this.color);

  final AiBrand brand;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.shortestSide;
    final c = Offset(size.width / 2, size.height / 2);
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;
    switch (brand) {
      case AiBrand.claude:
        // Tia sao 12 nan, độ dài xen kẽ
        paint.strokeWidth = s * 0.11;
        for (var i = 0; i < 12; i++) {
          final a = i * math.pi / 6;
          final inner = s * 0.10;
          final outer = s * (i.isEven ? 0.47 : 0.36);
          canvas.drawLine(
            c + Offset(math.cos(a), math.sin(a)) * inner,
            c + Offset(math.cos(a), math.sin(a)) * outer,
            paint,
          );
        }
      case AiBrand.codex:
        // Hoa 6 cánh: sáu vòng ôm xoay đều 60 độ
        paint.strokeWidth = s * 0.085;
        for (var i = 0; i < 6; i++) {
          canvas.save();
          canvas.translate(c.dx, c.dy);
          canvas.rotate(i * math.pi / 3);
          canvas.drawRRect(
            RRect.fromRectAndRadius(
              Rect.fromCenter(
                center: Offset(0, -s * 0.17),
                width: s * 0.40,
                height: s * 0.56,
              ),
              Radius.circular(s * 0.20),
            ),
            paint,
          );
          canvas.restore();
        }
      case AiBrand.antigravity:
        // Vòm "A": hai nét nghiêng gặp nhau ở đỉnh tròn, thanh ngang thấp và một chấm "phản trọng lực"
        paint.strokeWidth = s * 0.13;
        final path = Path()
          ..moveTo(s * 0.14, s * 0.84)
          ..quadraticBezierTo(s * 0.50, s * -0.12, s * 0.86, s * 0.84);
        canvas.drawPath(path, paint);
        paint.strokeWidth = s * 0.10;
        canvas.drawLine(
          Offset(s * 0.33, s * 0.64),
          Offset(s * 0.67, s * 0.64),
          paint,
        );
        canvas.drawCircle(
          Offset(s * 0.5, s * 0.08),
          s * 0.045,
          Paint()..color = color,
        );
    }
  }

  @override
  bool shouldRepaint(covariant _BrandPainter old) =>
      old.brand != brand || old.color != color;
}

/// Nhãn hãng dạng viên thuốc: biểu tượng + chữ cùng màu chủ đạo của hãng (huy hiệu CLI, tiêu đề quota...).
/// [brand] null thì dùng màu `fallback` (mặc định `onSurfaceVariant`) và không có biểu tượng.
class AiBrandBadge extends StatelessWidget {
  const AiBrandBadge({
    super.key,
    required this.brand,
    required this.label,
    this.iconSize = 12,
    this.filled = true,
    this.fallback,
    this.style,
  });

  final AiBrand? brand;
  final String label;
  final double iconSize;

  /// Có nền tint nhạt của hãng (false: chỉ biểu tượng + chữ, không nền).
  final bool filled;
  final Color? fallback;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = brand?.color ?? fallback ?? scheme.onSurfaceVariant;
    final text = Text(
      label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: (style ?? Theme.of(context).textTheme.labelSmall)?.copyWith(
        fontWeight: FontWeight.w700,
        color: color,
      ),
    );
    final row = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (brand != null) ...[
          AiBrandIcon(brand: brand!, size: iconSize),
          const SizedBox(width: 5),
        ],
        Flexible(child: text),
      ],
    );
    if (!filled) return row;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.35), width: 0.7),
      ),
      child: row,
    );
  }
}
