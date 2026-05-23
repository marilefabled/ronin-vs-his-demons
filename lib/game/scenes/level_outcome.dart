import 'dart:math' as math;

import 'package:flame/components.dart';
import 'package:flutter/painting.dart';

import '../flamekut_game.dart';

/// Centered HUD card shown after a level ends — win or lose. Stars are
/// drawn via Path (no font glyph reliance) so they never tofu. Lives on
/// the camera viewport so it's immune to camera zoom.
class LevelOutcome extends Component {
  LevelOutcome({
    this.stars,
    required this.lines,
  }) : super(priority: 2000);

  /// 0..3 filled stars to draw above the text. null = no stars row (defeats / run progress).
  final int? stars;
  final List<String> lines;

  double _t = 0;

  @override
  void update(double dt) {
    super.update(dt);
    _t += dt;
  }

  @override
  void render(Canvas canvas) {
    final fade = (_t / 0.35).clamp(0.0, 1.0);
    final cx = FlamekutGame.worldW / 2;
    var y = FlamekutGame.worldH * 0.46;

    // Stars row
    if (stars != null) {
      _drawStarsRow(canvas, cx, y, stars!, fade);
      y += 96;
    }

    // Text lines
    for (var i = 0; i < lines.length; i++) {
      final isFirst = i == 0;
      final lineFade = ((_t - 0.15 - i * 0.10) / 0.35).clamp(0.0, 1.0);
      final fontSize = isFirst ? 52.0 : 28.0;
      final color = isFirst
          ? const Color(0xEEEFE7D6)
          : const Color(0xCCEFE7D6);
      final weight =
          isFirst ? FontWeight.w300 : FontWeight.w400;
      final fontStyle = isFirst ? FontStyle.normal : FontStyle.italic;

      final tp = TextPainter(
        text: TextSpan(
          text: lines[i],
          style: TextStyle(
            color: color.withValues(alpha: color.a * lineFade),
            fontSize: fontSize,
            fontWeight: weight,
            fontStyle: fontStyle,
            letterSpacing: isFirst ? 6 : 4,
            height: 1.0,
            shadows: [
              Shadow(
                color: Color.fromRGBO(20, 17, 14, 0.95 * lineFade),
                blurRadius: 14,
                offset: const Offset(0, 4),
              ),
              Shadow(
                color: Color.fromRGBO(20, 17, 14, 0.65 * lineFade),
                blurRadius: 4,
              ),
            ],
          ),
        ),
        textAlign: TextAlign.center,
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: FlamekutGame.worldW * 0.82);
      tp.paint(canvas, Offset(cx - tp.width / 2, y));
      y += tp.height + (isFirst ? 18 : 10);
    }
  }

  void _drawStarsRow(Canvas canvas, double cx, double y, int filled, double fade) {
    const totalStars = 3;
    const radius = 32.0;
    const gap = 92.0;
    final startX = cx - ((totalStars - 1) * gap) / 2;
    for (var i = 0; i < totalStars; i++) {
      final x = startX + i * gap;
      final isFilled = i < filled;
      // Stagger fade-in slightly
      final starFade = ((_t - 0.10 * i) / 0.45).clamp(0.0, 1.0);
      _drawStar(canvas, Offset(x, y), radius, isFilled, starFade);
    }
  }

  void _drawStar(Canvas canvas, Offset center, double r, bool filled, double fade) {
    if (fade <= 0) return;
    // 5-point star path
    final path = Path();
    for (var i = 0; i < 10; i++) {
      final a = -math.pi / 2 + i * math.pi / 5;
      final rr = i.isEven ? r : r * 0.45;
      final pt = center + Offset(math.cos(a) * rr, math.sin(a) * rr);
      if (i == 0) {
        path.moveTo(pt.dx, pt.dy);
      } else {
        path.lineTo(pt.dx, pt.dy);
      }
    }
    path.close();

    if (filled) {
      // Pop scale (1.3 → 1.0) for satisfaction
      final scale = 1.0 + (1 - fade) * 0.3;
      canvas.save();
      canvas.translate(center.dx, center.dy);
      canvas.scale(scale, scale);
      canvas.translate(-center.dx, -center.dy);

      final glow = Paint()
        ..color = Color.fromRGBO(245, 168, 96, 0.55 * fade)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 14);
      canvas.drawCircle(center, r + 4, glow);

      final fill = Paint()
        ..color = Color.fromRGBO(220, 88, 60, 0.95 * fade);
      canvas.drawPath(path, fill);

      final rim = Paint()
        ..color = Color.fromRGBO(245, 240, 225, 0.85 * fade)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2;
      canvas.drawPath(path, rim);
      canvas.restore();
    } else {
      final outline = Paint()
        ..color = Color.fromRGBO(239, 231, 214, 0.45 * fade)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2;
      canvas.drawPath(path, outline);
    }
  }
}
