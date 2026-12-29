import 'package:flutter/material.dart';
import '../services/api_client.dart';

class PairedDevicesScreen extends StatefulWidget {
  final CloudApiClient api;

  const PairedDevicesScreen({super.key, required this.api});

  @override
  State<PairedDevicesScreen> createState() => _PairedDevicesScreenState();
}

class _PairedDevicesScreenState extends State<PairedDevicesScreen> {
  bool _loading = true;
  String? _error;
  List<dynamic> _devices = [];
  List<dynamic> _audit = [];
  String _actionFilter = '';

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
      final results = await Future.wait([
        widget.api.getDevices(),
        widget.api.getAuditLogs(limit: 100, action: _actionFilter),
      ]);
      if (!mounted) return;
      setState(() {
        _devices = results[0];
        _audit = results[1];
        _loading = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  Color _statusColor(String status) {
    switch (status) {
      case 'Active':
        return const Color(0xFF4ADE80);
      case 'Idle':
        return const Color(0xFF38BDF8);
      case 'Expired':
        return Colors.amber;
      default:
        return Colors.redAccent;
    }
  }

  Future<void> _revoke(int id, String name) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Revoke Device'),
        content: Text('Revoke access for "$name"? It will immediately get 401 Unauthorized.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Revoke'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await widget.api.revokeDevice('$id');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Revoked "$name"')));
      }
      await _load();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Revoke failed: $e')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Paired Devices & Activity', style: TextStyle(fontSize: 16)),
          actions: [
            IconButton(icon: const Icon(Icons.refresh), onPressed: _loading ? null : _load),
          ],
          bottom: const TabBar(
            tabs: [
              Tab(text: 'Devices'),
              Tab(text: 'Activity Log'),
            ],
          ),
        ),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : _error != null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(_error!, textAlign: TextAlign.center, style: const TextStyle(color: Colors.redAccent)),
                    ),
                  )
                : TabBarView(
                    children: [
                      _buildDevicesTab(),
                      _buildAuditTab(),
                    ],
                  ),
      ),
    );
  }

  Widget _buildDevicesTab() {
    if (_devices.isEmpty) {
      return const Center(child: Text('No paired devices found', style: TextStyle(color: Colors.white54)));
    }
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView.separated(
        padding: const EdgeInsets.all(14),
        itemCount: _devices.length,
        separatorBuilder: (_, _) => const SizedBox(height: 8),
        itemBuilder: (_, idx) {
          final d = _devices[idx] as Map<String, dynamic>;
          final status = (d['status'] as String?) ?? (d['revoked'] == 1 ? 'Revoked' : 'Idle');
          final role = (d['role'] as String?) ?? 'admin';
          final isRevoked = status == 'Revoked';
          final color = _statusColor(status);
          return Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: const Color(0xFF141417),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: Colors.white10),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              d['device_name'] as String? ?? 'Device',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                            decoration: BoxDecoration(
                              color: color.withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(status, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: color)),
                          ),
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                            decoration: BoxDecoration(
                              color: Colors.white10,
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(role, style: const TextStyle(fontSize: 10, color: Colors.white70)),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'IP: ${d['last_ip'] ?? '—'} • Seen: ${(d['last_seen_at'] as String?)?.isNotEmpty == true ? d['last_seen_at'] : 'Never'}',
                        style: const TextStyle(fontSize: 11, color: Colors.white54),
                      ),
                      Text(
                        'Expires: ${d['expires_at'] ?? 'Never'}',
                        style: const TextStyle(fontSize: 11, color: Colors.white38),
                      ),
                    ],
                  ),
                ),
                if (!isRevoked)
                  TextButton(
                    onPressed: () => _revoke(d['id'] as int, d['device_name'] as String? ?? 'Device'),
                    child: const Text('Revoke', style: TextStyle(color: Colors.redAccent)),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _buildAuditTab() {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
          child: DropdownButtonFormField<String>(
            initialValue: _actionFilter,
            decoration: const InputDecoration(labelText: 'Filter Action', isDense: true),
            items: const [
              DropdownMenuItem(value: '', child: Text('All Actions')),
              DropdownMenuItem(value: 'device_paired', child: Text('device_paired')),
              DropdownMenuItem(value: 'device_revoked', child: Text('device_revoked')),
              DropdownMenuItem(value: 'token_renewed', child: Text('token_renewed')),
              DropdownMenuItem(value: 'tokens_rotated', child: Text('tokens_rotated')),
              DropdownMenuItem(value: 'network_mode_changed', child: Text('network_mode_changed')),
              DropdownMenuItem(value: 'file_uploaded', child: Text('file_uploaded')),
              DropdownMenuItem(value: 'file_moved', child: Text('file_moved')),
              DropdownMenuItem(value: 'file_renamed', child: Text('file_renamed')),
              DropdownMenuItem(value: 'item_trashed', child: Text('item_trashed')),
              DropdownMenuItem(value: 'item_restored', child: Text('item_restored')),
              DropdownMenuItem(value: 'trash_emptied', child: Text('trash_emptied')),
              DropdownMenuItem(value: 'duplicates_resolved', child: Text('duplicates_resolved')),
            ],
            onChanged: (v) {
              setState(() => _actionFilter = v ?? '');
              _load();
            },
          ),
        ),
        Expanded(
          child: _audit.isEmpty
              ? const Center(child: Text('No audit entries', style: TextStyle(color: Colors.white54)))
              : RefreshIndicator(
                  onRefresh: _load,
                  child: ListView.separated(
                    padding: const EdgeInsets.all(14),
                    itemCount: _audit.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 6),
                    itemBuilder: (_, idx) {
                      final a = _audit[idx] as Map<String, dynamic>;
                      return Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: const Color(0xFF141417),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text(
                                  a['action'] as String? ?? '',
                                  style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13, color: Color(0xFF38BDF8)),
                                ),
                                Text(
                                  a['created_at'] as String? ?? '',
                                  style: const TextStyle(fontSize: 10, color: Colors.white38),
                                ),
                              ],
                            ),
                            const SizedBox(height: 3),
                            Text(
                              '${a['actor_name'] ?? 'System'} (${a['actor_ip'] ?? '—'}) → ${a['target'] ?? ''}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 12, color: Colors.white70),
                            ),
                            if ((a['details'] as String?)?.isNotEmpty == true)
                              Text(
                                a['details'] as String,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 11, color: Colors.white54),
                              ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
        ),
      ],
    );
  }
}
