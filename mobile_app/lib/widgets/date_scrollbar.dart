import 'package:flutter/material.dart';
import '../core/app_theme.dart';

class DateScrollbar extends StatefulWidget {
  final List<dynamic> buckets;
  final int totalItems;
  final void Function(int startOffset, String label) onJumpToBucket;

  const DateScrollbar({
    super.key,
    required this.buckets,
    required this.totalItems,
    required this.onJumpToBucket,
  });

  @override
  State<DateScrollbar> createState() => _DateScrollbarState();
}

class _DateScrollbarState extends State<DateScrollbar> {
  static const _months = [
    '', 'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];

  bool _dragging = false;
  double _fraction = 0.0;
  String _label = '';

  String _fmtBucket(Map<String, dynamic> b) {
    final mo = (b['month'] as int?) ?? 1;
    final yr = (b['year'] as int?) ?? 1970;
    final mName = (mo >= 1 && mo <= 12) ? _months[mo] : '$mo';
    return '$mName $yr';
  }

  void _updateFromDy(double dy, double height) {
    if (widget.buckets.isEmpty || height <= 0) return;
    final f = (dy / height).clamp(0.0, 1.0);
    final idx = (f * (widget.buckets.length - 1)).round().clamp(0, widget.buckets.length - 1);
    final b = widget.buckets[idx] as Map<String, dynamic>;
    final lbl = _fmtBucket(b);
    setState(() {
      _fraction = f;
      _label = lbl;
    });
  }

  void _commitDrag() {
    if (widget.buckets.isEmpty) return;
    final idx = (_fraction * (widget.buckets.length - 1)).round().clamp(0, widget.buckets.length - 1);
    final b = widget.buckets[idx] as Map<String, dynamic>;
    final off = (b['start_offset'] as int?) ?? 0;
    widget.onJumpToBucket(off, _fmtBucket(b));
  }

  @override
  Widget build(BuildContext context) {
    if (widget.buckets.length < 2) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (ctx, constraints) {
        final h = constraints.maxHeight;
        final thumbTop = (_fraction * (h - 44)).clamp(0.0, (h - 44).clamp(0.0, double.infinity));
        return Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.topRight,
          children: [
            if (_dragging && _label.isNotEmpty)
              Positioned(
                right: 44,
                top: thumbTop.clamp(4.0, (h - 36).clamp(4.0, double.infinity)),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  decoration: BoxDecoration(
                    color: const Color(0xEE18181B),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: Colors.white24),
                  ),
                  child: Text(
                    _label,
                    style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w700),
                  ),
                ),
              ),
            GestureDetector(
              behavior: HitTestBehavior.translucent,
              onVerticalDragStart: (d) {
                setState(() => _dragging = true);
                _updateFromDy(d.localPosition.dy, h);
              },
              onVerticalDragUpdate: (d) => _updateFromDy(d.localPosition.dy, h),
              onVerticalDragEnd: (_) {
                _commitDrag();
                setState(() => _dragging = false);
              },
              onVerticalDragCancel: () => setState(() => _dragging = false),
              child: SizedBox(
                width: 34,
                height: h,
                child: Align(
                  alignment: Alignment.topRight,
                  child: Container(
                    margin: EdgeInsets.only(top: thumbTop, right: 4),
                    width: _dragging ? 12 : 6,
                    height: 44,
                    decoration: BoxDecoration(
                      color: _dragging ? AppColors.accent : Colors.white38,
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
