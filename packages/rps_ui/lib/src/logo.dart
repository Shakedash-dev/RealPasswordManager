import 'package:material_ui/material_ui.dart';

import 'theme.dart';

/// The Split Key mark (docs/logos/splitkey.svg): a key cut in two, the
/// computer's half in [color], the phone's half in cobalt. Drawn in a
/// 100x100 box; the mark spans x 8-92, y 29-67.
class SplitKeyLogo extends StatelessWidget {
  final double size;

  /// Bow and shank. Defaults to the theme's text colour.
  final Color? color;
  final Color bit;
  const SplitKeyLogo({
    super.key,
    this.size = 32,
    this.color,
    this.bit = Rps.cobalt,
  });

  @override
  Widget build(BuildContext context) => CustomPaint(
    size: Size.square(size),
    painter: _SplitKey(color ?? Theme.of(context).colorScheme.onSurface, bit),
  );
}

class _SplitKey extends CustomPainter {
  final Color ink, bit;
  _SplitKey(this.ink, this.bit);

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 100, size.height / 100);
    final p = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 9
      ..color = ink;
    canvas.drawCircle(const Offset(30, 50), 17, p);
    canvas.drawLine(const Offset(47, 50), const Offset(60, 50), p);
    p
      ..color = bit
      ..strokeCap = StrokeCap.square;
    canvas.drawPath(
      Path()
        ..moveTo(66, 50)
        ..lineTo(88, 50)
        ..moveTo(78, 50)
        ..lineTo(78, 63)
        ..moveTo(88, 50)
        ..lineTo(88, 59),
      p,
    );
  }

  @override
  bool shouldRepaint(_SplitKey old) => old.ink != ink || old.bit != bit;
}

/// Logo + "RPS" wordmark, for headers.
class RpsLockup extends StatelessWidget {
  final double size;
  final Color? color;
  final Color bit;
  const RpsLockup({
    super.key,
    this.size = 28,
    this.color,
    this.bit = Rps.cobalt,
  });

  @override
  Widget build(BuildContext context) {
    final c = color ?? Theme.of(context).colorScheme.onSurface;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SplitKeyLogo(size: size * 1.4, color: c, bit: bit),
        const SizedBox(width: 6),
        Text(
          'RPS',
          style: Rps.w(Rps.display, size * 0.8, 800, spacing: 0.5, color: c),
        ),
      ],
    );
  }
}
