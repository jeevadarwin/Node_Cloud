import 'package:flutter/material.dart';
import '../core/app_theme.dart';
import '../services/api_client.dart';

class StorageHealthScreen extends StatefulWidget {
  final CloudApiClient api;

  const StorageHealthScreen({super.key, required this.api});

  @override
  State<StorageHealthScreen> createState() => _StorageHealthScreenState();
}

class _StorageHealthScreenState extends State<StorageHealthScreen> {
  bool _loading = true;
  Map<String, dynamic>? _data;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({bool refresh = false}) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final res = await widget.api.getStorageHealth(refresh: refresh);
      if (mounted) setState(() => _data = res);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final drives = (_data?['drives'] as List<dynamic>?) ?? [];
    final backup = (_data?['backup_status'] as Map<String, dynamic>?) ?? {};
    final phoneBackup = (backup['phone_media_backup'] as Map<String, dynamic>?) ?? {};
    final dbBackup = (backup['database_backup'] as Map<String, dynamic>?) ?? {};

    return Scaffold(
      appBar: AppBar(
        title: const Text('Storage Health & Backups'),
        actions: [
          IconButton(
            tooltip: 'Force Refresh SMART',
            icon: const Icon(Icons.refresh),
            onPressed: _loading ? null : () => _load(refresh: true),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(child: Text(_error!, style: const TextStyle(color: Colors.redAccent)))
              : ListView(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 28),
                  children: [
                    _buildBackupCard(
                      title: 'PHONE MEDIA BACKUP',
                      icon: Icons.phonelink_ring_outlined,
                      summary: phoneBackup,
                      fallbackLastSuccess: (backup['last_phone_backup_at'] as String?) ?? '',
                      showCounts: true,
                    ),
                    const SizedBox(height: 10),
                    _buildBackupCard(
                      title: 'DATABASE BACKUP',
                      icon: Icons.storage_outlined,
                      summary: dbBackup,
                      fallbackLastSuccess: (backup['last_db_backup_at'] as String?) ?? '',
                      showCounts: false,
                    ),
                    const SizedBox(height: 10),
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _kv(
                              'Recycle Bin Usage',
                              '${backup['trash_item_count'] ?? 0} item(s) • ${AppFormatters.fmtBytes((backup['trash_bytes'] as int?) ?? 0)}',
                            ),
                            const SizedBox(height: 6),
                            const Text(
                              'Server Cache: Automatically routed to the drive tagged Fastest (falls back to host data/cache if offline).',
                              style: TextStyle(fontSize: 11, color: Colors.white60),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    ...drives.map((raw) {
                      final d = raw as Map<String, dynamic>;
                      final avail = d['available'] == true;
                      final hs = !avail ? 'Offline' : ((d['health_status'] as String?) ?? 'Unknown');
                      final (badgeColor, badgeIcon) = _healthBadgeStyle(hs);
                      final smart = d['smart_supported'] == true;
                      final tier = (d['speed_tier'] as String?) ?? 'lower';
                      final isCache = d['is_cache_drive'] == true;
                      final isFastest = tier == 'fastest';
                      final tierText = isFastest
                          ? (isCache ? 'Fastest • Used for Caching' : 'Fastest • Offline Fallback')
                          : 'Lower';
                      final tierColor = isFastest ? const Color(0xFF38BDF8) : Colors.white60;
                      return Card(
                        margin: const EdgeInsets.only(bottom: 10),
                        child: Padding(
                          padding: const EdgeInsets.all(14),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                children: [
                                  Expanded(
                                    child: Text(
                                      '${d['drive']} (${d['path']})',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontWeight: FontWeight.w700),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                    decoration: BoxDecoration(
                                      color: badgeColor.withValues(alpha: 0.15),
                                      borderRadius: BorderRadius.circular(999),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(badgeIcon, size: 12, color: badgeColor),
                                        const SizedBox(width: 4),
                                        Text(hs, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: badgeColor)),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                decoration: BoxDecoration(
                                  color: tierColor.withValues(alpha: 0.14),
                                  borderRadius: BorderRadius.circular(999),
                                ),
                                child: Text(
                                  tierText,
                                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: tierColor),
                                ),
                              ),
                              if (avail) ...[
                                const SizedBox(height: 8),
                                LinearProgressIndicator(
                                  value: (((d['used_percent'] as num?) ?? 0) / 100.0).clamp(0.0, 1.0),
                                  minHeight: 5,
                                  valueColor: AlwaysStoppedAnimation(badgeColor),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  '${d['free_gb']} GB free of ${d['total_gb']} GB (${d['used_percent']}% used)',
                                  style: const TextStyle(fontSize: 12, color: Colors.white70),
                                ),
                                const SizedBox(height: 8),
                                if (smart)
                                  Wrap(
                                    spacing: 12,
                                    runSpacing: 4,
                                    children: [
                                      if (d['temperature'] != null) Text('Temp: ${d['temperature']}°C', style: const TextStyle(fontSize: 12)),
                                      if (d['wear'] != null) Text('Wear: ${d['wear']}%', style: const TextStyle(fontSize: 12)),
                                      if (d['read_errors'] != null) Text('Read Err: ${d['read_errors']}', style: const TextStyle(fontSize: 12)),
                                      if (d['write_errors'] != null) Text('Write Err: ${d['write_errors']}', style: const TextStyle(fontSize: 12)),
                                      if (d['power_on_hours'] != null) Text('Hours: ${d['power_on_hours']}h', style: const TextStyle(fontSize: 12)),
                                    ],
                                  )
                                else
                                  const Text(
                                    'SMART reliability counters not exposed by drive/USB enclosure',
                                    style: TextStyle(fontSize: 11, color: Colors.white54),
                                  ),
                              ],
                            ],
                          ),
                        ),
                      );
                    }),
                  ],
                ),
    );
  }

  (Color, IconData) _healthBadgeStyle(String status) {
    switch (status) {
      case 'Healthy':
        return (AppColors.green, Icons.check_circle_outline);
      case 'Warning':
        return (Colors.amber, Icons.warning_amber_rounded);
      case 'Critical':
        return (Colors.redAccent, Icons.error_outline);
      case 'Offline':
        return (Colors.redAccent, Icons.usb_off);
      case 'Unknown':
      default:
        return (Colors.white60, Icons.help_outline);
    }
  }

  Widget _buildBackupCard({
    required String title,
    required IconData icon,
    required Map<String, dynamic> summary,
    required String fallbackLastSuccess,
    required bool showCounts,
  }) {
    final lastOk = (summary['last_successful_at'] as String?) ?? fallbackLastSuccess;
    final lastTry = (summary['last_attempted_at'] as String?) ?? '';
    final status = (summary['last_status'] as String?) ?? 'never';
    final err = (summary['last_error'] as String?) ?? '';
    final scanned = (summary['files_scanned'] as int?) ?? 0;
    final uploaded = (summary['files_uploaded'] as int?) ?? 0;
    final skipped = (summary['files_skipped'] as int?) ?? 0;
    final failed = (summary['files_failed'] as int?) ?? 0;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, size: 15, color: AppColors.accent),
                const SizedBox(width: 6),
                Text(title, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppColors.accent, letterSpacing: 1.0)),
                const Spacer(),
                Text(
                  status.toUpperCase(),
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    color: status == 'failed'
                        ? Colors.redAccent
                        : status == 'partial'
                            ? Colors.amber
                            : AppColors.green,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            _kv('Last Successful', lastOk.isNotEmpty ? lastOk : 'Never'),
            if (lastTry.isNotEmpty && lastTry != lastOk) ...[
              const SizedBox(height: 4),
              _kv('Last Attempted', lastTry),
            ],
            if (showCounts && (scanned > 0 || uploaded > 0 || failed > 0)) ...[
              const SizedBox(height: 4),
              _kv('Latest Counts', '$uploaded uploaded • $skipped skipped • $failed failed ($scanned scanned)'),
            ],
            if (err.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text('Error: $err', style: const TextStyle(fontSize: 11, color: Colors.redAccent)),
            ],
          ],
        ),
      ),
    );
  }

  Widget _kv(String k, String v) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(k, style: const TextStyle(fontSize: 12, color: Colors.white60)),
        Text(v, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
      ],
    );
  }
}
