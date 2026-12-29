import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../core/app_theme.dart';

class StorageHistoryChart extends StatelessWidget {
  final String range;
  final List<dynamic> points;
  final int deltaBytes;
  final bool loading;
  final Color mutedFg;
  final ValueChanged<String> onRangeChanged;

  const StorageHistoryChart({
    super.key,
    required this.range,
    required this.points,
    required this.deltaBytes,
    required this.loading,
    required this.mutedFg,
    required this.onRangeChanged,
  });

  @override
  Widget build(BuildContext context) {
    final sign = deltaBytes >= 0 ? '+' : '-';
    final deltaLabel = '$sign${AppFormatters.fmtBytes(deltaBytes.abs())} ${range == "30d" ? "this month" : "this week"}';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(height: 20, color: Colors.white10),
        Row(
          children: [
            Text(
              'USAGE TREND',
              style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: mutedFg, letterSpacing: 0.9),
            ),
            const SizedBox(width: 8),
            if (points.length >= 2)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: AppColors.accent.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  deltaLabel,
                  style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: AppColors.accent),
                ),
              ),
            const Spacer(),
            _rangeChip('7D', '7d'),
            const SizedBox(width: 6),
            _rangeChip('30D', '30d'),
          ],
        ),
        const SizedBox(height: 10),
        SizedBox(
          height: 82,
          width: double.infinity,
          child: loading
              ? const Center(child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)))
              : points.length < 2
                  ? Center(
                      child: Text(
                        'Collecting snapshots every 6h — trend appears after 2+ points',
                        style: TextStyle(fontSize: 11, color: mutedFg),
                      ),
                    )
                  : CustomPaint(
                      painter: _UsageLinePainter(
                        points: points.cast<Map<String, dynamic>>(),
                        lineColor: AppColors.accent,
                      ),
                    ),
        ),
      ],
    );
  }

  Widget _rangeChip(String label, String value) {
    final active = range == value;
    return GestureDetector(
      onTap: () => onRangeChanged(value),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
        decoration: BoxDecoration(
          color: active ? AppColors.accent.withValues(alpha: 0.2) : Colors.white.withValues(alpha: 0.05),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: active ? AppColors.accent.withValues(alpha: 0.5) : Colors.white12),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 10,
            fontWeight: FontWeight.w700,
            color: active ? AppColors.accent : mutedFg,
          ),
        ),
      ),
    );
  }
}

class _UsageLinePainter extends CustomPainter {
  final List<Map<String, dynamic>> points;
  final Color lineColor;

  _UsageLinePainter({required this.points, required this.lineColor});

  @override
  void paint(Canvas canvas, Size size) {
    if (points.length < 2 || size.width <= 0 || size.height <= 0) return;

    final values = points.map((p) => ((p['used_bytes'] as num?) ?? 0).toDouble()).toList();
    double minV = values.reduce(math.min);
    double maxV = values.reduce(math.max);
    if ((maxV - minV).abs() < 1) {
      minV = math.max(0, minV - 1024);
      maxV = maxV + 1024;
    }

    final pts = <Offset>[];
    for (int i = 0; i < values.length; i++) {
      final x = (i / (values.length - 1)) * size.width;
      final norm = (values[i] - minV) / (maxV - minV);
      final y = size.height - 8 - norm * (size.height - 16);
      pts.add(Offset(x, y));
    }

    final linePath = Path()..moveTo(pts.first.dx, pts.first.dy);
    for (int i = 1; i < pts.length; i++) {
      final prev = pts[i - 1];
      final cur = pts[i];
      final cx = (prev.dx + cur.dx) / 2;
      linePath.cubicTo(cx, prev.dy, cx, cur.dy, cur.dx, cur.dy);
    }

    final areaPath = Path.from(linePath)
      ..lineTo(pts.last.dx, size.height)
      ..lineTo(pts.first.dx, size.height)
      ..close();

    final fillPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [lineColor.withValues(alpha: 0.30), lineColor.withValues(alpha: 0.0)],
      ).createShader(Rect.fromLTWH(0, 0, size.width, size.height));
    canvas.drawPath(areaPath, fillPaint);

    final strokePaint = Paint()
      ..color = lineColor
      ..strokeWidth = 2.2
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    canvas.drawPath(linePath, strokePaint);

    canvas.drawCircle(pts.last, 3.5, Paint()..color = lineColor);
  }

  @override
  bool shouldRepaint(covariant _UsageLinePainter old) =>
      old.points != points || old.lineColor != lineColor;
}
