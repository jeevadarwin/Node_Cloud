import 'dart:async';
import 'package:flutter/material.dart';
import '../core/app_theme.dart';

class ContainerSyncLoader extends StatelessWidget {
  final int current;
  final int total;
  final String label;
  final int bytesDone;
  final int bytesTotal;
  final VoidCallback? onCancel;

  const ContainerSyncLoader({
    super.key,
    required this.current,
    required this.total,
    required this.label,
    this.bytesDone = 0,
    this.bytesTotal = 0,
    this.onCancel,
  });

  @override
  Widget build(BuildContext context) {
    final pct = bytesTotal > 0
        ? (bytesDone / bytesTotal).clamp(0.0, 1.0)
        : (total > 0 ? (current / total).clamp(0.0, 1.0) : 0.0);
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF0B0D10),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: Colors.white12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Loading · $current / $total',
                  style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600),
                ),
              ),
              Text(
                '${(pct * 100).round()}%',
                style: const TextStyle(color: Color(0xFF4ADE80), fontFamily: 'monospace', fontWeight: FontWeight.w700),
              ),
              if (onCancel != null) ...[
                const SizedBox(width: 8),
                TextButton(
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: onCancel,
                  child: const Text('Cancel', style: TextStyle(color: Colors.redAccent, fontSize: 12)),
                ),
              ],
            ],
          ),
          const SizedBox(height: 2),
          Text(
            bytesTotal > 0
                ? '${AppFormatters.fmtBytes(bytesDone)} / ${AppFormatters.fmtBytes(bytesTotal)} · $label'
                : label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Colors.white54, fontSize: 11),
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: 136,
            width: double.infinity,
            child: ClipRect(
              child: CustomPaint(painter: _IsoContainerPainter(progress: pct)),
            ),
          ),
        ],
      ),
    );
  }
}

class _IsoContainerPainter extends CustomPainter {
  final double progress;
  _IsoContainerPainter({required this.progress});

  @override
  void paint(Canvas canvas, Size size) {
    const L = 10, W = 3, H = 3;
    final isoW = (L + W) * 0.866;
    final isoH = (L + W) * 0.5 + H;
    final tW = (size.width * 0.88) / isoW;
    final tH = (size.height * 0.88) / isoH;
    final t = (tW < tH ? tW : tH).clamp(6.0, 18.0);
    final ox = size.width / 2 - ((L - W) / 2) * 0.866 * t;
    final oy = size.height / 2 - ((L + W) * 0.5 - H) * 0.5 * t;

    Offset p(double x, double y, double z) =>
        Offset(ox + (x - y) * 0.866 * t, oy + (x + y) * 0.5 * t - z * t);

    void poly(List<Offset> pts, Color fill, [Color? stroke]) {
      final path = Path()..moveTo(pts[0].dx, pts[0].dy);
      for (int i = 1; i < pts.length; i++) {
        path.lineTo(pts[i].dx, pts[i].dy);
      }
      path.close();
      canvas.drawPath(path, Paint()..color = fill);
      if (stroke != null) {
        canvas.drawPath(path, Paint()..color = stroke..style = PaintingStyle.stroke..strokeWidth = 0.9);
      }
    }

    poly([p(0, 0, 0), p(L.toDouble(), 0, 0), p(L.toDouble(), W.toDouble(), 0), p(0, W.toDouble(), 0)], const Color(0xFF3A3027));
    poly([p(0, 0, 0), p(L.toDouble(), 0, 0), p(L.toDouble(), 0, H.toDouble()), p(0, 0, H.toDouble())], const Color(0x2294A3B8), const Color(0x5594A3B8));
    poly([p(0, 0, 0), p(0, W.toDouble(), 0), p(0, W.toDouble(), H.toDouble()), p(0, 0, H.toDouble())], const Color(0x3394A3B8), const Color(0x5594A3B8));

    const totalBoxes = 24;
    final count = (progress * totalBoxes).round();
    const hues = [Color(0xFF3B82F6), Color(0xFFF59E0B), Color(0xFF22C55E), Color(0xFFA855F7)];
    int drawn = 0;
    for (int x = 0; x < L && drawn < count; x += 2) {
      for (int y = 0; y < W && drawn < count; y++) {
        for (int z = 0; z < H && drawn < count; z++) {
          final base = hues[drawn % hues.length];
          final a = p(x.toDouble(), y + 1.0, z.toDouble());
          final b = p(x + 1.8, y + 1.0, z.toDouble());
          final c = p(x + 1.8, y.toDouble(), z.toDouble());
          final a2 = p(x.toDouble(), y + 1.0, z + 0.9);
          final b2 = p(x + 1.8, y + 1.0, z + 0.9);
          final c2 = p(x + 1.8, y.toDouble(), z + 0.9);
          final d2 = p(x.toDouble(), y.toDouble(), z + 0.9);
          poly([a, b, b2, a2], base.withValues(alpha: 0.72), Colors.black38);
          poly([b, c, c2, b2], base.withValues(alpha: 0.85), Colors.black38);
          poly([a2, b2, c2, d2], base, Colors.black38);
          drawn++;
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _IsoContainerPainter oldDelegate) => oldDelegate.progress != progress;
}

class DotMatrixLoader extends StatefulWidget {
  final int current;
  final int total;
  final int bytesDone;
  final int bytesTotal;
  final VoidCallback? onCancel;

  const DotMatrixLoader({
    super.key,
    required this.current,
    required this.total,
    this.bytesDone = 0,
    this.bytesTotal = 0,
    this.onCancel,
  });

  @override
  State<DotMatrixLoader> createState() => _DotMatrixLoaderState();
}

class _DotMatrixLoaderState extends State<DotMatrixLoader> {
  static const _frames = [
    [14, 7, 0, 8, 6, 13, 20],
    [14, 7, 13, 20, 16, 27, 21],
    [14, 20, 27, 21, 34, 24, 28],
    [27, 21, 34, 28, 41, 32, 35],
    [34, 28, 41, 35, 48, 40, 42],
    [34, 28, 41, 35, 48, 42, 46],
    [34, 28, 41, 35, 48, 42, 38],
    [34, 28, 41, 35, 48, 30, 21],
    [34, 28, 41, 48, 21, 22, 14],
    [34, 28, 41, 21, 14, 16, 27],
    [34, 28, 21, 14, 10, 20, 27],
    [28, 21, 14, 4, 13, 20, 27],
    [28, 21, 14, 12, 6, 13, 20],
    [28, 21, 14, 6, 13, 20, 11],
    [28, 21, 14, 6, 13, 20, 10],
    [14, 6, 13, 20, 9, 7, 21],
  ];

  int _frameIdx = 0;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (mounted) setState(() => _frameIdx = (_frameIdx + 1) % _frames.length);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final active = _frames[_frameIdx];
    final pct = (widget.bytesTotal > 0
            ? (widget.bytesDone / widget.bytesTotal)
            : (widget.total > 0 ? widget.current / widget.total : 0.0))
        .clamp(0.0, 1.0);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: Colors.black,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Colors.white12),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 56,
            height: 56,
            child: GridView.builder(
              physics: const NeverScrollableScrollPhysics(),
              itemCount: 49,
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 7,
                mainAxisSpacing: 2,
                crossAxisSpacing: 2,
              ),
              itemBuilder: (_, i) {
                final on = active.contains(i);
                return AnimatedContainer(
                  duration: const Duration(milliseconds: 80),
                  decoration: BoxDecoration(
                    color: on ? Colors.white : Colors.white12,
                    borderRadius: BorderRadius.circular(2),
                  ),
                );
              },
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Loading (${widget.current}/${widget.total}) · ${(pct * 100).round()}%',
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600, fontSize: 14),
                ),
                if (widget.bytesTotal > 0) ...[
                  const SizedBox(height: 2),
                  Text(
                    '${AppFormatters.fmtBytes(widget.bytesDone)} / ${AppFormatters.fmtBytes(widget.bytesTotal)}',
                    style: const TextStyle(color: Colors.white70, fontSize: 11, fontFamily: 'monospace'),
                  ),
                ],
                const SizedBox(height: 6),
                LinearProgressIndicator(
                  value: pct,
                  minHeight: 3,
                  backgroundColor: Colors.white12,
                  valueColor: const AlwaysStoppedAnimation(Color(0xFF38BDF8)),
                ),
              ],
            ),
          ),
          if (widget.onCancel != null)
            IconButton(
              icon: const Icon(Icons.close, color: Colors.redAccent, size: 20),
              tooltip: 'Cancel upload',
              onPressed: widget.onCancel,
            ),
        ],
      ),
    );
  }
}
