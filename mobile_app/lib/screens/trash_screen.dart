import 'package:flutter/material.dart';
import '../core/app_theme.dart';
import '../services/api_client.dart';

class TrashScreen extends StatefulWidget {
  final CloudApiClient api;
  final Future<void> Function()? onChanged;

  const TrashScreen({super.key, required this.api, this.onChanged});

  @override
  State<TrashScreen> createState() => _TrashScreenState();
}

class _TrashScreenState extends State<TrashScreen> {
  bool _loading = true;
  List<dynamic> _items = [];
  String? _error;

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
      final list = await widget.api.getTrash();
      if (mounted) setState(() => _items = list);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating));
  }

  Future<void> _restore(int id) async {
    try {
      final res = await widget.api.restoreTrash(id);
      await _load();
      await widget.onChanged?.call();
      _snack('Restored to ${res['restored_path']}');
    } catch (e) {
      _snack('Restore failed: $e');
    }
  }

  Future<void> _deletePermanent(int id, String name) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete Permanently'),
        content: Text('Permanently delete "$name"? This cannot be undone.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await widget.api.deleteTrashPermanent(id);
      await _load();
      _snack('Permanently deleted');
    } catch (e) {
      _snack('Delete failed: $e');
    }
  }

  Future<void> _emptyTrash() async {
    if (_items.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Empty Recycle Bin'),
        content: Text('Permanently delete all ${_items.length} trashed item(s)? This cannot be undone.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Empty Trash'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      final res = await widget.api.emptyTrash();
      await _load();
      _snack('Emptied ${res['deleted_count']} item(s)');
    } catch (e) {
      _snack('Failed to empty trash: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Recycle Bin (30 Days)'),
        actions: [
          if (_items.isNotEmpty)
            TextButton.icon(
              onPressed: _emptyTrash,
              icon: const Icon(Icons.delete_forever, color: Colors.redAccent, size: 18),
              label: const Text('Empty', style: TextStyle(color: Colors.redAccent)),
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(child: Text(_error!, style: const TextStyle(color: Colors.redAccent)))
              : _items.isEmpty
                  ? const Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.delete_outline, size: 52, color: Colors.white30),
                          SizedBox(height: 10),
                          Text('Recycle Bin is empty', style: TextStyle(color: Colors.white54)),
                        ],
                      ),
                    )
                  : RefreshIndicator(
                      onRefresh: _load,
                      child: ListView.builder(
                        padding: const EdgeInsets.fromLTRB(14, 8, 14, 24),
                        itemCount: _items.length,
                        itemBuilder: (_, idx) {
                          final it = _items[idx] as Map<String, dynamic>;
                          final id = it['id'] as int;
                          final name = (it['filename'] as String?) ?? (it['original_rel_path'] as String? ?? 'Item');
                          final size = (it['size_bytes'] as int?) ?? 0;
                          final days = (it['days_remaining'] as int?) ?? 0;
                          return Card(
                            margin: const EdgeInsets.only(bottom: 8),
                            child: ListTile(
                              title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
                              subtitle: Text(
                                '${it['original_drive']}/${it['original_rel_path']}\n${AppFormatters.fmtBytes(size)} • $days day(s) left',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 12),
                              ),
                              isThreeLine: true,
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  IconButton(
                                    tooltip: 'Restore',
                                    icon: const Icon(Icons.restore_outlined, color: Color(0xFF4ADE80)),
                                    onPressed: () => _restore(id),
                                  ),
                                  IconButton(
                                    tooltip: 'Delete Permanently',
                                    icon: const Icon(Icons.delete_forever_outlined, color: Colors.redAccent),
                                    onPressed: () => _deletePermanent(id, name),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
    );
  }
}
