import 'package:flutter/material.dart';

/// A responsive app shortcut with a staggered entrance and a small press response.
class CloudAppIcon extends StatefulWidget {
  final String label;
  final IconData icon;
  final bool compact;
  final VoidCallback onTap;
  final int index;

  const CloudAppIcon({
    super.key,
    required this.label,
    required this.icon,
    this.compact = false,
    required this.onTap,
    required this.index,
  });

  @override
  State<CloudAppIcon> createState() => _CloudAppIconState();
}

class _CloudAppIconState extends State<CloudAppIcon>
    with SingleTickerProviderStateMixin {
  late final AnimationController _entrance;
  bool _hovered = false;
  bool _pressed = false;

  @override
  void initState() {
    super.initState();
    _entrance = AnimationController(
      vsync: this,
      duration: Duration(milliseconds: 380 + (widget.index.clamp(0, 8) * 30)),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _entrance.value = 1;
    } else if (!_entrance.isAnimating && _entrance.value == 0) {
      _entrance.forward();
    }
  }

  @override
  void dispose() {
    _entrance.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduced = MediaQuery.disableAnimationsOf(context);
    final scheme = Theme.of(context).colorScheme;
    final iconColor = scheme.onSurface.withValues(alpha: .85);
    final duration = reduced
        ? Duration.zero
        : const Duration(milliseconds: 130);
    return AnimatedBuilder(
      animation: _entrance,
      builder: (context, child) {
        final delay =
            (widget.index.clamp(0, 8) * 30) /
            (380 + widget.index.clamp(0, 8) * 30);
        final progress = Curves.easeOutCubic.transform(
          ((_entrance.value - delay) / (1 - delay)).clamp(0.0, 1.0),
        );
        return Opacity(
          opacity: progress,
          child: Transform.translate(
            offset: Offset(0, reduced ? 0 : 12 * (1 - progress)),
            child: child,
          ),
        );
      },
      child: Semantics(
        button: true,
        label: widget.label,
        child: ExcludeSemantics(
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            onEnter: (_) => setState(() => _hovered = true),
            onExit: (_) => setState(() {
              _hovered = false;
              _pressed = false;
            }),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: (_) => setState(() => _pressed = true),
              onTapCancel: () => setState(() => _pressed = false),
              onTapUp: (_) => setState(() => _pressed = false),
              onTap: widget.onTap,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  AnimatedScale(
                    scale: _pressed ? .94 : 1,
                    duration: duration,
                    curve: Curves.easeOut,
                    child: AnimatedSlide(
                      offset: Offset(0, _hovered && !reduced ? -.035 : 0),
                      duration: duration,
                      child: AnimatedContainer(
                        duration: duration,
                        width: widget.compact ? 42 : 60,
                        height: widget.compact ? 42 : 60,
                        decoration: BoxDecoration(
                          color: scheme.onSurface.withValues(
                            alpha: _hovered ? .11 : .045,
                          ),
                          borderRadius: BorderRadius.circular(
                            widget.compact ? 12 : 15,
                          ),
                          border: Border.all(
                            color: scheme.onSurface.withValues(
                              alpha: _hovered ? .22 : .12,
                            ),
                          ),
                        ),
                        child: Center(
                          child: AnimatedScale(
                            scale: _hovered && !reduced ? 1.06 : 1,
                            duration: duration,
                            child: Icon(
                              widget.icon,
                              color: iconColor,
                              size: widget.compact ? 20 : 26,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 7),
                  Text(
                    widget.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurface,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
