import 'package:flutter/material.dart';
import '../core/app_theme.dart';
import '../services/api_client.dart';
import '../widgets/auth_network_image.dart';

class SimilarPhotosScreen extends StatefulWidget {
  final CloudApiClient api;
  final Future<void> Function()? onChanged;

  const SimilarPhotosScreen({
    super.key,
    required this.api,
    this.onChanged,
  });

  @override
  State<SimilarPhotosScreen> createState() => _SimilarPhotosScreenState();
}

class _SimilarPhotosScreenState extends State<SimilarPhotosScreen> {
  bool _loading = true;
  bool _deleting = false;
  List<dynamic> _groups = [];
  final Set<int> _selectedIds = {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final groups = await widget.api.getSimilarPhotos();
      if (mounted) {
        setState(() {
          _groups = groups;
          _selectedIds.clear();
          _loading = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _trashSelected() async {
    if (_selectedIds.isEmpty || _deleting) return;
    setState(() => _deleting = true);
    try {
      final count = await widget.api.deletePhotos(_selectedIds.toList());
      await widget.onChanged?.call();
      await _load();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Moved $count photo(s) to Recycle Bin')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Trash failed: $e')));
      }
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Similar Photos Review'),
        actions: [
          IconButton(icon: const Icon(Icons.refresh), onPressed: _loading ? null : _load),
        ],
      ),
      bottomNavigationBar: _selectedIds.isEmpty
          ? null
          : SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
                  onPressed: _deleting ? null : _trashSelected,
                  icon: const Icon(Icons.delete_outline),
                  label: Text('Move ${_selectedIds.length} to Recycle Bin'),
                ),
              ),
            ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _groups.isEmpty
              ? const Center(child: Text('No visually similar burst groups found'))
              : ListView.builder(
                  padding: const EdgeInsets.all(14),
                  itemCount: _groups.length,
                  itemBuilder: (_, gi) {
                    final grp = _groups[gi] as Map<String, dynamic>;
                    final items = (grp['items'] as List<dynamic>? ?? []);
                    return Card(
                      margin: const EdgeInsets.only(bottom: 14),
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Group #${grp['group_id']} • ${items.length} similar shots',
                              style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
                            ),
                            const SizedBox(height: 10),
                            SizedBox(
                              height: 175,
                              child: ListView.separated(
                                scrollDirection: Axis.horizontal,
                                itemCount: items.length,
                                separatorBuilder: (_, _) => const SizedBox(width: 10),
                                itemBuilder: (_, idx) {
                                  final it = items[idx] as Map<String, dynamic>;
                                  final pid = it['id'] as int;
                                  final sel = _selectedIds.contains(pid);
                                  final resStr = '${it['width'] ?? 0}×${it['height'] ?? 0}';
                                  final szStr = AppFormatters.fmtBytes((it['size_bytes'] as int?) ?? 0);
                                  return GestureDetector(
                                    onTap: () => setState(() {
                                      if (sel) {
                                        _selectedIds.remove(pid);
                                      } else {
                                        _selectedIds.add(pid);
                                      }
                                    }),
                                    child: Container(
                                      width: 126,
                                      decoration: BoxDecoration(
                                        borderRadius: BorderRadius.circular(12),
                                        border: Border.all(
                                          color: sel ? Colors.redAccent : Colors.white12,
                                          width: sel ? 2.5 : 1,
                                        ),
                                      ),
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Expanded(
                                            child: Stack(
                                              fit: StackFit.expand,
                                              children: [
                                                ClipRRect(
                                                  borderRadius: const BorderRadius.vertical(top: Radius.circular(10)),
                                                  child: AuthNetworkImage(
                                                    url: widget.api.photoThumbUrl(pid),
                                                    api: widget.api,
                                                    memCacheWidth: 400,
                                                    fit: BoxFit.cover,
                                                  ),
                                                ),
                                                Positioned(
                                                  top: 6,
                                                  right: 6,
                                                  child: Icon(
                                                    sel ? Icons.check_circle : Icons.radio_button_unchecked,
                                                    color: sel ? Colors.redAccent : Colors.white70,
                                                    size: 20,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                          Padding(
                                            padding: const EdgeInsets.all(6),
                                            child: Column(
                                              crossAxisAlignment: CrossAxisAlignment.start,
                                              children: [
                                                Text(resStr, style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w700)),
                                                Text(szStr, style: const TextStyle(fontSize: 10, color: Colors.white60)),
                                              ],
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
    );
  }
}
