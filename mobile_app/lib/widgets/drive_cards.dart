import 'package:flutter/material.dart';

class SummaryCard extends StatelessWidget {
  final String title;
  final String k1;
  final String v1;
  final String k2;
  final String v2;
  final Color v2Color;
  final Color mutedBg;
  final Color mutedFg;

  const SummaryCard({
    super.key,
    required this.title,
    required this.k1,
    required this.v1,
    required this.k2,
    required this.v2,
    required this.v2Color,
    required this.mutedBg,
    required this.mutedFg,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: mutedBg, borderRadius: BorderRadius.circular(18)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500)),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(k1, style: TextStyle(fontSize: 12, color: mutedFg)),
              Text(v1, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500)),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(k2, style: TextStyle(fontSize: 12, color: mutedFg)),
              Text(v2, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: v2Color)),
            ],
          ),
        ],
      ),
    );
  }
}

class WalletCardWidget extends StatefulWidget {
  final bool isDark;
  final String title;
  final String badge;
  final bool isOffline;
  final String? pathText;
  final String? healthLabel;
  final String? tierLabel;

  const WalletCardWidget({
    super.key,
    required this.isDark,
    required this.title,
    required this.badge,
    this.isOffline = false,
    this.pathText,
    this.healthLabel,
    this.tierLabel,
  });

  @override
  State<WalletCardWidget> createState() => _WalletCardWidgetState();
}

class _WalletCardWidgetState extends State<WalletCardWidget> {
  bool _showPath = false;

  @override
  Widget build(BuildContext context) {
    final isDark = widget.isDark;
    final isOffline = widget.isOffline;
    return Opacity(
      opacity: isOffline ? 0.65 : 1.0,
      child: Container(
        width: 280,
        height: 175,
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(18),
          border: isOffline ? Border.all(color: Colors.redAccent.withValues(alpha: 0.35)) : null,
          gradient: isOffline
              ? const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0xFF18181B), Color(0xFF101013)],
                )
              : (isDark
                  ? const LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [Color(0xFF1D1D20), Color(0xFF0A0A0B)],
                    )
                  : const LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [Color(0xFFF2F2F4), Color(0xFFC7C8CC), Color(0xFFA9AAAE)],
                    )),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.35),
              blurRadius: 18,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: Stack(
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                if (widget.badge.isNotEmpty)
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(999),
                          color: isOffline ? Colors.redAccent.withValues(alpha: 0.16) : Colors.transparent,
                          border: Border.all(
                            color: isOffline
                                ? Colors.redAccent.withValues(alpha: 0.6)
                                : (isDark ? Colors.white38 : Colors.black26),
                          ),
                        ),
                        child: Text(
                          widget.badge,
                          style: TextStyle(
                            fontSize: 11,
                            color: isOffline ? Colors.redAccent : (isDark ? Colors.white : Colors.black87),
                          ),
                        ),
                      ),
                      if ((widget.tierLabel != null && widget.tierLabel!.isNotEmpty) ||
                          (widget.healthLabel != null && widget.healthLabel!.isNotEmpty))
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (widget.tierLabel != null && widget.tierLabel!.isNotEmpty)
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                margin: EdgeInsets.only(
                                  right: (widget.healthLabel != null && widget.healthLabel!.isNotEmpty) ? 6 : 0,
                                ),
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(999),
                                  color: widget.tierLabel!.startsWith('Fastest')
                                      ? const Color(0xFF38BDF8).withValues(alpha: 0.16)
                                      : (isDark ? Colors.white10 : Colors.black12),
                                ),
                                child: Text(
                                  widget.tierLabel!,
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                    color: widget.tierLabel!.startsWith('Fastest')
                                        ? const Color(0xFF38BDF8)
                                        : (isDark ? Colors.white70 : Colors.black87),
                                  ),
                                ),
                              ),
                            if (widget.healthLabel != null && widget.healthLabel!.isNotEmpty)
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(999),
                                  color: widget.healthLabel == 'Low Space' || widget.healthLabel == 'Check Disk'
                                      ? Colors.amber.withValues(alpha: 0.2)
                                      : const Color(0xFF4ADE80).withValues(alpha: 0.14),
                                ),
                                child: Text(
                                  widget.healthLabel!,
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                    color: widget.healthLabel == 'Low Space' || widget.healthLabel == 'Check Disk'
                                        ? Colors.amber
                                        : const Color(0xFF4ADE80),
                                  ),
                                ),
                              ),
                          ],
                        ),
                    ],
                  )
                else
                  const SizedBox.shrink(),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Expanded(
                      child: Text(
                        widget.title,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                          color: isDark ? Colors.white.withValues(alpha: 0.9) : Colors.black87,
                        ),
                      ),
                    ),
                    if (widget.pathText != null)
                      GestureDetector(
                        onTap: () => setState(() => _showPath = !_showPath),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(999),
                            color: isDark ? Colors.white12 : Colors.black12,
                          ),
                          child: Text(
                            _showPath ? 'Hide path' : 'View path',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w500,
                              color: isDark ? Colors.white : Colors.black87,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
            if (widget.pathText != null)
              Center(
                child: AnimatedOpacity(
                  opacity: _showPath ? 1.0 : 0.0,
                  duration: const Duration(milliseconds: 240),
                  child: Text(
                    widget.pathText!,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 14,
                      color: isDark ? Colors.white : Colors.black87,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class DriveCarousel extends StatelessWidget {
  final List<dynamic> drives;
  final int carouselIndex;
  final ValueChanged<int> onPageChanged;
  final ValueChanged<String> onSelectDrive;
  final Color mutedBg;
  final Color mutedFg;

  const DriveCarousel({
    super.key,
    required this.drives,
    required this.carouselIndex,
    required this.onPageChanged,
    required this.onSelectDrive,
    required this.mutedBg,
    required this.mutedFg,
  });

  @override
  Widget build(BuildContext context) {
    final selected = drives.isNotEmpty ? drives[carouselIndex] as Map<String, dynamic> : null;
    return ListView(
      key: const ValueKey('carousel'),
      padding: const EdgeInsets.symmetric(vertical: 12),
      children: [
        SizedBox(
          height: 200,
          child: PageView.builder(
            controller: PageController(viewportFraction: 0.82, initialPage: carouselIndex),
            itemCount: drives.length,
            onPageChanged: onPageChanged,
            itemBuilder: (ctx, i) {
              final d = drives[i] as Map<String, dynamic>;
              final isCenter = i == carouselIndex;
              final tier = (d['speed_tier'] as String?) ?? 'lower';
              final isCache = d['is_cache_drive'] == true;
              final tierLabel = tier == 'fastest' ? (isCache ? 'Fastest · Cache' : 'Fastest') : 'Lower';
              return AnimatedScale(
                scale: isCenter ? 1.0 : 0.93,
                duration: const Duration(milliseconds: 260),
                curve: Curves.easeOutCubic,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: WalletCardWidget(
                    isDark: i % 2 == 0,
                    isOffline: d['available'] != true,
                    title: d['available'] == true
                        ? '${d['drive']} • ${d['free_gb']} GB free'
                        : '${d['drive']} • Disconnected',
                    badge: d['available'] == true ? 'Online' : 'Offline',
                    pathText: d['path'] as String?,
                    tierLabel: tierLabel,
                  ),
                ),
              );
            },
          ),
        ),
        if (selected != null)
          Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              children: [
                SizedBox(
                  width: double.infinity,
                  height: 44,
                  child: FilledButton(
                    onPressed: selected['available'] == true
                        ? () => onSelectDrive(selected['drive'] as String)
                        : null,
                    child: Text('Use ${selected['drive']}'),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: SummaryCard(
                        title: 'Selected',
                        k1: 'Free',
                        v1: '${selected['free_gb']} GB',
                        k2: 'Used',
                        v2: '${selected['used_percent']}%',
                        v2Color: const Color(0xFF38BDF8),
                        mutedBg: mutedBg,
                        mutedFg: mutedFg,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: SummaryCard(
                        title: 'Mount',
                        k1: 'Total',
                        v1: '${selected['total_gb']} GB',
                        k2: 'Status',
                        v2: selected['available'] == true ? 'Online' : 'Offline',
                        v2Color: const Color(0xFF4ADE80),
                        mutedBg: mutedBg,
                        mutedFg: mutedFg,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
      ],
    );
  }
}
