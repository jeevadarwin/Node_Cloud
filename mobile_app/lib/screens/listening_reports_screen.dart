import 'dart:math';
import 'package:flutter/material.dart';
import '../core/app_theme.dart';
import '../services/api_client.dart';

class ListeningReportsScreen extends StatefulWidget {
  final CloudApiClient api;
  const ListeningReportsScreen({super.key, required this.api});

  @override
  State<ListeningReportsScreen> createState() => _ListeningReportsScreenState();
}

class _ListeningReportsScreenState extends State<ListeningReportsScreen> {
  String _period = 'monthly';
  int _year = DateTime.now().year;
  int _month = DateTime.now().month;
  bool _loading = true;
  Map<String, dynamic> _data = {};
  String? _error;

  static const _monthNames = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final res = await widget.api.getMusicReports(
        period: _period,
        year: _year,
        month: _period == 'monthly' ? _month : null,
      );
      if (mounted) {
        setState(() {
          _data = res;
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  void _stepPeriod(int delta) {
    setState(() {
      if (_period == 'yearly') {
        _year += delta;
      } else {
        var m = _month + delta;
        var y = _year;
        if (m < 1) {
          m = 12;
          y--;
        } else if (m > 12) {
          m = 1;
          y++;
        }
        _month = m;
        _year = y;
      }
    });
    _load();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cardBg = isDark ? const Color(0xFF141418) : const Color(0xFFF3F4F6);
    final mutedFg = isDark ? Colors.white60 : Colors.black54;

    final totalSec = (_data['total_listen_seconds'] as num?)?.toInt() ?? 0;
    final totalHours = (totalSec / 3600.0).toStringAsFixed(1);
    final totalPlays = (_data['total_plays'] as num?)?.toInt() ?? 0;
    final activeDays = (_data['active_days'] as num?)?.toInt() ?? 0;
    final peakHour = _data['peak_hour'] as int?;
    final peakStr = peakHour == null
        ? '—'
        : '${peakHour.toString().padLeft(2, '0')}:00';

    final breakdown = ((_period == 'monthly'
                ? _data['daily_breakdown']
                : _data['monthly_breakdown']) as List<dynamic>?) ??
        [];
    final topTracks = (_data['top_tracks'] as List<dynamic>?) ?? [];
    final topArtists = (_data['top_artists'] as List<dynamic>?) ?? [];
    final topGenres = (_data['top_genres'] as List<dynamic>?) ?? [];

    return Scaffold(
      appBar: AppBar(
        title: const Text('Listening Reports', style: TextStyle(fontWeight: FontWeight.w700)),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Row(
              children: [
                SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(value: 'monthly', label: Text('Monthly')),
                    ButtonSegment(value: 'yearly', label: Text('Yearly')),
                  ],
                  selected: {_period},
                  onSelectionChanged: (s) {
                    setState(() => _period = s.first);
                    _load();
                  },
                ),
                const Spacer(),
                IconButton(
                  icon: const Icon(Icons.chevron_left),
                  onPressed: () => _stepPeriod(-1),
                ),
                Text(
                  _period == 'monthly' ? '${_monthNames[_month - 1]} $_year' : '$_year',
                  style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
                ),
                IconButton(
                  icon: const Icon(Icons.chevron_right),
                  onPressed: () => _stepPeriod(1),
                ),
              ],
            ),
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error != null
                    ? Center(child: Text(_error!, style: const TextStyle(color: Colors.redAccent)))
                    : ListView(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                        children: [
                          GridView.count(
                            crossAxisCount: 2,
                            shrinkWrap: true,
                            physics: const NeverScrollableScrollPhysics(),
                            mainAxisSpacing: 10,
                            crossAxisSpacing: 10,
                            childAspectRatio: 2.1,
                            children: [
                              _metricCard('Total Hours', '${totalHours}h', Icons.schedule, cardBg, mutedFg),
                              _metricCard('Total Plays', '$totalPlays', Icons.play_circle_outline, cardBg, mutedFg),
                              _metricCard('Active Days', '$activeDays', Icons.calendar_today_outlined, cardBg, mutedFg),
                              _metricCard('Peak Hour', peakStr, Icons.bolt_outlined, cardBg, mutedFg),
                            ],
                          ),
                          const SizedBox(height: 18),
                          Text(
                            _period == 'monthly' ? 'Daily Activity' : 'Monthly Activity',
                            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(height: 8),
                          Container(
                            height: 140,
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(color: cardBg, borderRadius: BorderRadius.circular(16)),
                            child: breakdown.isEmpty
                                ? Center(child: Text('No listening data for this period', style: TextStyle(color: mutedFg)))
                                : CustomPaint(
                                    painter: _ActivityBarPainter(
                                      buckets: breakdown.cast<Map<String, dynamic>>(),
                                    ),
                                    child: const SizedBox.expand(),
                                  ),
                          ),
                          if (topTracks.isNotEmpty) ...[
                            const SizedBox(height: 18),
                            const Text('Top Tracks', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
                            const SizedBox(height: 6),
                            ...topTracks.asMap().entries.map((e) {
                              final t = e.value as Map<String, dynamic>;
                              return ListTile(
                                dense: true,
                                contentPadding: EdgeInsets.zero,
                                leading: Text('#${e.key + 1}', style: const TextStyle(fontWeight: FontWeight.w700, color: Color(0xFF38BDF8))),
                                title: Text(t['title'] as String? ?? '', maxLines: 1, overflow: TextOverflow.ellipsis),
                                subtitle: Text(t['artist'] as String? ?? '', maxLines: 1, overflow: TextOverflow.ellipsis),
                                trailing: Text(
                                  '${t['plays']} plays • ${AppFormatters.fmtSec((t['seconds_listened'] as num?)?.toInt())}',
                                  style: TextStyle(fontSize: 11, color: mutedFg),
                                ),
                              );
                            }),
                          ],
                          if (topArtists.isNotEmpty) ...[
                            const SizedBox(height: 16),
                            const Text('Top Artists', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
                            const SizedBox(height: 6),
                            ...topArtists.map((a) {
                              final am = a as Map<String, dynamic>;
                              return ListTile(
                                dense: true,
                                contentPadding: EdgeInsets.zero,
                                leading: const Icon(Icons.person_outline, size: 18),
                                title: Text(am['artist'] as String? ?? ''),
                                trailing: Text(
                                  '${am['plays']} plays • ${AppFormatters.fmtSec((am['seconds_listened'] as num?)?.toInt())}',
                                  style: TextStyle(fontSize: 11, color: mutedFg),
                                ),
                              );
                            }),
                          ],
                          if (topGenres.isNotEmpty) ...[
                            const SizedBox(height: 16),
                            const Text('Top Genres', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: topGenres.map((g) {
                                final gm = g as Map<String, dynamic>;
                                return Chip(
                                  label: Text(
                                    '${gm['genre']} (${AppFormatters.fmtSec((gm['seconds_listened'] as num?)?.toInt())})',
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                );
                              }).toList(),
                            ),
                          ],
                        ],
                      ),
          ),
        ],
      ),
    );
  }

  Widget _metricCard(String label, String value, IconData icon, Color bg, Color mutedFg) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(14)),
      child: Row(
        children: [
          Icon(icon, color: const Color(0xFF38BDF8), size: 22),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(value, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
                Text(label, style: TextStyle(fontSize: 11, color: mutedFg)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ActivityBarPainter extends CustomPainter {
  final List<Map<String, dynamic>> buckets;
  _ActivityBarPainter({required this.buckets});

  @override
  void paint(Canvas canvas, Size size) {
    if (buckets.isEmpty) return;
    double maxVal = 1.0;
    for (final b in buckets) {
      final v = ((b['seconds_listened'] as num?)?.toDouble() ?? 0.0);
      final p = ((b['plays'] as num?)?.toDouble() ?? 0.0);
      maxVal = max(maxVal, v > 0 ? v : p);
    }

    final barCount = buckets.length;
    final gap = 3.0;
    final barW = max(3.0, (size.width - gap * (barCount - 1)) / barCount);
    final paint = Paint()
      ..color = const Color(0xFF38BDF8)
      ..style = PaintingStyle.fill;

    for (int i = 0; i < barCount; i++) {
      final b = buckets[i];
      final v = ((b['seconds_listened'] as num?)?.toDouble() ?? 0.0);
      final p = ((b['plays'] as num?)?.toDouble() ?? 0.0);
      final val = v > 0 ? v : p;
      final h = max(3.0, (val / maxVal) * (size.height - 6));
      final x = i * (barW + gap);
      final y = size.height - h;
      canvas.drawRRect(
        RRect.fromRectAndRadius(Rect.fromLTWH(x, y, barW, h), const Radius.circular(3)),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _ActivityBarPainter oldDelegate) =>
      oldDelegate.buckets != buckets;
}
