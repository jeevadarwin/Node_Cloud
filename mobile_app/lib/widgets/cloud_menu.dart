import 'package:flutter/material.dart';

class CloudMenuEntry {
  final String label;
  final VoidCallback onTap;
  const CloudMenuEntry(this.label, this.onTap);
}

Future<void> showCloudMenu(
  BuildContext context, {
  required List<CloudMenuEntry> entries,
  required bool connected,
  required VoidCallback onConnection,
}) async {
  final selection = await Navigator.of(context, rootNavigator: true).push<int>(
    PageRouteBuilder<int>(
      opaque: false,
      barrierDismissible: true,
      barrierLabel: 'Close menu',
      barrierColor: Colors.black54,
      transitionDuration: const Duration(milliseconds: 680),
      reverseTransitionDuration: const Duration(milliseconds: 300),
      pageBuilder: (routeContext, animation, secondaryAnimation) =>
          _CloudMenuPanel(
            animation: animation,
            entries: entries,
            connected: connected,
            onConnection: () => Navigator.of(routeContext).pop(-1),
            onSelect: (index) => Navigator.of(routeContext).pop(index),
          ),
      transitionsBuilder: (context, animation, secondaryAnimation, child) =>
          child,
    ),
  );
  if (!context.mounted || selection == null) return;
  if (selection == -1) {
    onConnection();
  } else {
    entries[selection].onTap();
  }
}

class _CloudMenuPanel extends StatelessWidget {
  final Animation<double> animation;
  final List<CloudMenuEntry> entries;
  final bool connected;
  final VoidCallback onConnection;
  final ValueChanged<int> onSelect;

  const _CloudMenuPanel({
    required this.animation,
    required this.entries,
    required this.connected,
    required this.onConnection,
    required this.onSelect,
  });

  double _phase(double value, double start, double end) =>
      ((value - start) / (end - start)).clamp(0.0, 1.0).toDouble();

  @override
  Widget build(BuildContext context) {
    final reduced = MediaQuery.disableAnimationsOf(context);
    return LayoutBuilder(
      builder: (context, box) {
        final width = box.maxWidth < 640 ? box.maxWidth : 380.0;
        return Align(
          alignment: Alignment.centerRight,
          child: SizedBox(
            width: width,
            height: double.infinity,
            child: AnimatedBuilder(
              animation: animation,
              builder: (context, _) {
                final t = reduced ? 1.0 : animation.value;
                Widget layer(double start, double end, Widget child) {
                  final p = Curves.easeOutQuart.transform(
                    _phase(t, start, end),
                  );
                  return FractionalTranslation(
                    translation: Offset(1 - p, 0),
                    child: child,
                  );
                }

                return ClipRect(
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      layer(
                        0,
                        462 / 680,
                        const ColoredBox(color: Color(0xff5550ed)),
                      ),
                      layer(
                        61 / 680,
                        462 / 680,
                        const ColoredBox(color: Color(0xff29284e)),
                      ),
                      layer(
                        109 / 680,
                        503 / 680,
                        Material(
                          color: const Color(0xff14161d),
                          child: SafeArea(
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(
                                24,
                                16,
                                24,
                                20,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Row(
                                    mainAxisAlignment:
                                        MainAxisAlignment.spaceBetween,
                                    children: [
                                      const Text(
                                        'NAVIGATION',
                                        style: TextStyle(
                                          color: Color(0xff8985ff),
                                          fontSize: 11,
                                          fontWeight: FontWeight.w700,
                                          letterSpacing: 1.1,
                                        ),
                                      ),
                                      TextButton(
                                        style: TextButton.styleFrom(
                                          backgroundColor: Colors.white,
                                          foregroundColor: Colors.black,
                                          shape: const StadiumBorder(),
                                          minimumSize: const Size(76, 32),
                                        ),
                                        onPressed: () =>
                                            Navigator.of(context).pop(),
                                        child: const CloudMenuToggleContent(
                                          open: true,
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 20),
                                  Expanded(
                                    child: SingleChildScrollView(
                                      child: Column(
                                        children: List.generate(
                                          entries.length,
                                          (i) {
                                            final p = Curves.easeOutQuart
                                                .transform(
                                                  _phase(t, .30 + i * .11, 1.0),
                                                );
                                            return Opacity(
                                              opacity: p,
                                              child: Transform.translate(
                                                offset: Offset(
                                                  0,
                                                  reduced ? 0 : 38 * (1 - p),
                                                ),
                                                child: _CloudMenuRow(
                                                  label: entries[i].label,
                                                  number: (i + 1)
                                                      .toString()
                                                      .padLeft(2, '0'),
                                                  onTap: () => onSelect(i),
                                                ),
                                              ),
                                            );
                                          },
                                        ),
                                      ),
                                    ),
                                  ),
                                  const Divider(color: Colors.white12),
                                  InkWell(
                                    onTap: onConnection,
                                    borderRadius: BorderRadius.circular(12),
                                    child: Container(
                                      padding: const EdgeInsets.all(14),
                                      decoration: BoxDecoration(
                                        borderRadius: BorderRadius.circular(12),
                                        border: Border.all(
                                          color: connected
                                              ? const Color(0xff275b43)
                                              : Colors.white24,
                                        ),
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          const Text(
                                            'SERVER STATUS',
                                            style: TextStyle(
                                              color: Colors.white60,
                                              fontSize: 10,
                                              fontWeight: FontWeight.w700,
                                            ),
                                          ),
                                          const SizedBox(height: 6),
                                          Text(
                                            connected
                                                ? '●  Connected to server'
                                                : '●  Server offline',
                                            style: TextStyle(
                                              color: connected
                                                  ? const Color(0xff48df91)
                                                  : Colors.orangeAccent,
                                              fontWeight: FontWeight.w700,
                                              fontSize: 13,
                                            ),
                                          ),
                                          const SizedBox(height: 3),
                                          const Text(
                                            'Tap to manage connection',
                                            style: TextStyle(
                                              color: Colors.white60,
                                              fontSize: 11,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        );
      },
    );
  }
}

class _CloudMenuRow extends StatefulWidget {
  final String label;
  final String number;
  final VoidCallback onTap;
  const _CloudMenuRow({
    required this.label,
    required this.number,
    required this.onTap,
  });

  @override
  State<_CloudMenuRow> createState() => _CloudMenuRowState();
}

class _CloudMenuRowState extends State<_CloudMenuRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 130),
      margin: const EdgeInsets.only(bottom: 5),
      decoration: BoxDecoration(
        color: _hovered ? const Color(0xff20222d) : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
      ),
      child: InkWell(
        onHover: (value) => setState(() => _hovered = value),
        onTap: widget.onTap,
        hoverColor: Colors.transparent,
        splashColor: const Color(0x227d78ff),
        highlightColor: const Color(0x147d78ff),
        focusColor: const Color(0x227d78ff),
        borderRadius: BorderRadius.circular(10),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 13),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  widget.label,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 19,
                    height: 1.2,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                widget.number,
                style: const TextStyle(
                  color: Color(0xff8985ff),
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

void showCloudInfo(
  BuildContext context, {
  required String title,
  required List<Widget> children,
}) {
  Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (context) => Scaffold(
        appBar: AppBar(title: Text(title)),
        body: ListView(padding: const EdgeInsets.all(20), children: children),
      ),
    ),
  );
}

class CloudMenuToggleContent extends StatelessWidget {
  final bool open;
  const CloudMenuToggleContent({super.key, required this.open});

  @override
  Widget build(BuildContext context) {
    final reduced = MediaQuery.disableAnimationsOf(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        AnimatedSwitcher(
          duration: reduced ? Duration.zero : const Duration(milliseconds: 220),
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeOutCubic,
          transitionBuilder: (child, animation) => FadeTransition(
            opacity: animation,
            child: SlideTransition(
              position: Tween<Offset>(
                begin: const Offset(0, .25),
                end: Offset.zero,
              ).animate(animation),
              child: child,
            ),
          ),
          child: Text(
            open ? 'CLOSE' : 'MENU',
            key: ValueKey(open),
            style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w800),
          ),
        ),
        const SizedBox(width: 5),
        TweenAnimationBuilder<double>(
          tween: Tween(begin: 0, end: open ? .125 : 0),
          duration: reduced ? Duration.zero : const Duration(milliseconds: 360),
          curve: Curves.easeOutQuart,
          builder: (context, turns, child) =>
              Transform.rotate(angle: turns * 6.283185307179586, child: child),
          child: const Icon(Icons.add, size: 16),
        ),
      ],
    );
  }
}
