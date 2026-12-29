import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../services/api_client.dart';
import '../widgets/storage_history_chart.dart';

class StorageDetailsScreen extends StatefulWidget {
  final CloudApiClient api;
  final List<dynamic> volumes;
  final double capacity;
  final double free;
  final Map<String, dynamic> breakdown;
  const StorageDetailsScreen({
    super.key,
    required this.api,
    required this.capacity,
    required this.free,
    required this.breakdown,
    this.volumes = const [],
  });
  @override
  State<StorageDetailsScreen> createState() => _StorageDetailsScreenState();
}

class _StorageDetailsScreenState extends State<StorageDetailsScreen> {
  String range = '7d';
  List<dynamic> points = [];
  int delta = 0;
  bool loading = true;
  String? error;
  int request = 0;
  int? selected;
  @override
  void initState() {
    super.initState();
    load(range);
  }

  Future<void> load(String next) async {
    final id = ++request;
    setState(() {
      range = next;
      loading = true;
      error = null;
    });
    try {
      final data = await widget.api.getStorageHistory(range: next);
      if (!mounted || id != request) return;
      setState(() {
        points = data['points'] as List<dynamic>? ?? [];
        delta = (data['delta_bytes'] as num?)?.toInt() ?? 0;
        loading = false;
      });
    } catch (e) {
      if (mounted && id == request) {
        setState(() {
          loading = false;
          error = e.toString();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final used = math.max(0.0, widget.capacity - widget.free);
    final ratio = widget.capacity > 0
        ? (used / widget.capacity).clamp(0.0, 1.0)
        : 0.0;
    final categories = <(String, String, Color)>[
      ('Photos', 'photos', const Color(0xff38bdf8)),
      ('Videos', 'videos', const Color(0xfff43f5e)),
      ('Music', 'music', const Color(0xff4ade80)),
      ('Books', 'books', const Color(0xffa78bfa)),
      ('Other', 'other', const Color(0xff94a3b8)),
    ];
    final sizes = categories
        .map(
          (c) => math.max(
            0.0,
            ((widget.breakdown[c.$2] as num?)?.toDouble() ?? 0) / 1073741824,
          ),
        )
        .toList();
    // Keep category proportions within the reported used capacity.
    final sum = sizes.fold<double>(0, (a, b) => a + b);
    final scale = sum > used && sum > 0 ? used / sum : 1.0;
    final colors = categories.map((c) => c.$3).toList();
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return Scaffold(
      appBar: AppBar(title: const Text('Storage details')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Card(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  children: [
                    Semantics(
                      label: '${(ratio * 100).round()} percent used',
                      child: SizedBox(
                        width: 210,
                        height: 210,
                        child: TweenAnimationBuilder<double>(
                          tween: Tween(begin: 0, end: 1),
                          duration: const Duration(milliseconds: 900),
                          curve: Curves.easeOutCubic,
                          builder: (context, progress, _) => CustomPaint(
                            painter: _RingPainter(
                              ratio,
                              sizes.map((s) => s * scale).toList(),
                              widget.capacity,
                              colors,
                              progress,
                            ),
                            child: Center(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    '${(selected == null ? used * progress : sizes[selected!]).toStringAsFixed(1)} GB',
                                    style: const TextStyle(
                                      fontSize: 25,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  Text(
                                    selected == null
                                        ? 'Used'
                                        : '${categories[selected!].$1} · ${widget.capacity > 0 ? (sizes[selected!] / widget.capacity * 100).toStringAsFixed(2) : '0.00'}%',
                                    style: TextStyle(color: muted),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 18,
                      runSpacing: 8,
                      children: [
                        Text(
                          '${used.toStringAsFixed(1)} of ${widget.capacity.toStringAsFixed(1)} GB used',
                        ),
                        Text('${widget.free.toStringAsFixed(1)} GB free'),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 18),
            Text(
              'Usage breakdown',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 8),
            Card(
              child: Column(
                children: [
                  for (int i = 0; i < categories.length; i++)
                    ListTile(
                      selected: selected == i,
                      onTap: () =>
                          setState(() => selected = selected == i ? null : i),
                      leading: CircleAvatar(
                        radius: 7,
                        backgroundColor: colors[i],
                      ),
                      title: Text(categories[i].$1),
                      trailing: Text('${sizes[i].toStringAsFixed(1)} GB'),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 18),
            if (widget.volumes.isNotEmpty) ...[
              const SizedBox(height: 18),
              Text(
                'Storage by disk',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 4),
              Text(
                'Select a disk to see its indexed file types.',
                style: TextStyle(color: muted),
              ),
              const SizedBox(height: 8),
              for (final volume in widget.volumes)
                if (volume is Map<String, dynamic>)
                  _VolumeCard(
                    key: ValueKey(volume['volume_id']),
                    volume: volume,
                    api: widget.api,
                  ),
            ],
            const SizedBox(height: 18),
            Text('Usage trend', style: Theme.of(context).textTheme.titleLarge),
            if (error != null)
              TextButton(
                onPressed: () => load(range),
                child: const Text('Could not load trend. Retry'),
              )
            else
              StorageHistoryChart(
                range: range,
                points: points,
                deltaBytes: delta,
                loading: loading,
                mutedFg: muted,
                onRangeChanged: load,
              ),
          ],
        ),
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  final double ratio, capacity, progress;
  final List<double> sizes;
  final List<Color> colors;
  _RingPainter(
    this.ratio,
    this.sizes,
    this.capacity,
    this.colors,
    this.progress,
  );
  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.shortestSide / 2 - 12;
    final rect = Rect.fromCircle(center: center, radius: radius);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 16
      ..strokeCap = StrokeCap.butt
      ..color = const Color(0xff64748b).withValues(alpha: 0.22);
    canvas.drawCircle(center, radius, paint);
    if (capacity <= 0) return;
    // Always render physical usage, even when the index has no category data.
    // The unclassified remainder stays visible underneath the category arcs.
    final classified = sizes.fold<double>(0, (sum, value) => sum + value);
    final usedSweep = 2 * math.pi * ratio * progress;
    if (usedSweep > 0) {
      paint.color = classified > 0
          ? const Color(0xff94a3b8)
          : const Color(0xff38bdf8);
      canvas.drawArc(rect, -math.pi / 2, usedSweep, false, paint);
    }
    double start = -math.pi / 2;
    for (int i = 0; i < sizes.length; i++) {
      final sweep = sizes[i] / capacity * 2 * math.pi;
      final visible = math.min(
        sweep,
        math.max(0.0, usedSweep - (start + math.pi / 2)),
      );
      if (visible > 0) {
        paint.color = colors[i];
        canvas.drawArc(rect, start, visible, false, paint);
      }
      start += sweep;
    }
  }

  @override
  bool shouldRepaint(covariant _RingPainter old) => true;
}

class _VolumeCard extends StatefulWidget {
  final Map<String, dynamic> volume;
  final CloudApiClient api;
  const _VolumeCard({super.key, required this.volume, required this.api});
  @override
  State<_VolumeCard> createState() => _VolumeCardState();
}

class _VolumeCardState extends State<_VolumeCard> {
  Future<Map<String, dynamic>>? breakdown;
  static const categories = [
    ('Photos', 'photos', Color(0xff38bdf8)),
    ('Videos', 'videos', Color(0xfff43f5e)),
    ('Music', 'music', Color(0xff4ade80)),
    ('Books', 'books', Color(0xffa78bfa)),
    ('Other', 'other', Color(0xff94a3b8)),
  ];

  @override
  Widget build(BuildContext context) {
    final names = (widget.volume['drives'] as List<dynamic>?) ?? [];
    if (names.isEmpty) return const SizedBox.shrink();
    final total =
        ((widget.volume['total_bytes'] as num?)?.toDouble() ?? 0) / 1073741824;
    final used =
        ((widget.volume['used_bytes'] as num?)?.toDouble() ?? 0) / 1073741824;
    return Card(
      child: ExpansionTile(
        key: PageStorageKey(names.first.toString()),
        onExpansionChanged: (open) {
          if (open && breakdown == null) {
            setState(
              () => breakdown = widget.api.getVolumeBreakdown(
                names.first.toString(),
              ),
            );
          }
        },
        title: Text(
          names.join(' / '),
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 5),
            Text(
              '${used.toStringAsFixed(1)} of ${total.toStringAsFixed(1)} GB used',
            ),
            const SizedBox(height: 7),
            LinearProgressIndicator(
              value: total > 0 ? (used / total).clamp(0.0, 1.0) : 0,
            ),
            const SizedBox(height: 5),
          ],
        ),
        children: [
          if (breakdown != null)
            FutureBuilder<Map<String, dynamic>>(
              future: breakdown,
              builder: (context, snapshot) {
                if (snapshot.hasError) {
                  return TextButton(
                    onPressed: () => setState(
                      () => breakdown = widget.api.getVolumeBreakdown(
                        names.first.toString(),
                      ),
                    ),
                    child: const Text('Could not load breakdown. Retry'),
                  );
                }
                if (!snapshot.hasData) {
                  return const Padding(
                    padding: EdgeInsets.all(16),
                    child: CircularProgressIndicator(),
                  );
                }
                return Column(
                  children: [
                    for (final c in categories)
                      ListTile(
                        dense: true,
                        leading: CircleAvatar(radius: 6, backgroundColor: c.$3),
                        title: Text(c.$1),
                        trailing: Text(
                          '${(((snapshot.data![c.$2] as num?)?.toDouble() ?? 0) / 1073741824).toStringAsFixed(2)} GB',
                        ),
                      ),
                  ],
                );
              },
            ),
        ],
      ),
    );
  }
}
