import 'package:material_ui/material_ui.dart';

import '../../core/app_theme.dart';

class ScreenPlayMark extends StatelessWidget {
  const ScreenPlayMark({super.key, required this.width, required this.height});

  final double width;
  final double height;

  @override
  Widget build(BuildContext context) => CustomPaint(
    size: Size(width, height),
    painter: _ScreenPlayPainter(
      accent: Theme.of(context).colorScheme.primary,
      surface: context.palette.surface,
      border: context.palette.border,
    ),
  );
}

class _ScreenPlayPainter extends CustomPainter {
  const _ScreenPlayPainter({
    required this.accent,
    required this.surface,
    required this.border,
  });

  final Color accent;
  final Color surface;
  final Color border;

  @override
  void paint(Canvas canvas, Size size) {
    final screen = Rect.fromLTWH(
      size.width * 0.06,
      size.height * 0.08,
      size.width * 0.88,
      size.height * 0.68,
    );
    final panel = RRect.fromRectAndRadius(
      screen,
      const Radius.circular(AppRadii.artwork),
    );
    canvas.drawRRect(panel, Paint()..color = surface);
    canvas.drawRRect(
      panel,
      Paint()
        ..color = border
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.3,
    );

    final accentLine = Paint()
      ..color = accent.withValues(alpha: 0.75)
      ..strokeWidth = 2.2
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(
      Offset(screen.left + 10, screen.top + 12),
      Offset(screen.left + 10, screen.bottom - 12),
      accentLine,
    );

    final center = Offset(screen.center.dx + 3, screen.center.dy);
    final play = Path()
      ..moveTo(center.dx - 7, center.dy - 11)
      ..lineTo(center.dx + 11, center.dy)
      ..lineTo(center.dx - 7, center.dy + 11)
      ..close();
    canvas.drawPath(play, Paint()..color = accent);

    final standPaint = Paint()
      ..color = border
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    final standTop = screen.bottom + 5;
    canvas.drawLine(
      Offset(screen.center.dx, standTop),
      Offset(screen.center.dx, size.height - 15),
      standPaint,
    );
    canvas.drawLine(
      Offset(size.width * 0.34, size.height - 12),
      Offset(size.width * 0.66, size.height - 12),
      standPaint,
    );
  }

  @override
  bool shouldRepaint(covariant _ScreenPlayPainter oldDelegate) =>
      oldDelegate.accent != accent ||
      oldDelegate.surface != surface ||
      oldDelegate.border != border;
}
