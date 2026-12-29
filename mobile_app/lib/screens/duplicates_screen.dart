import 'package:flutter/material.dart';
import '../core/app_theme.dart';
import '../services/api_client.dart';

class DuplicatesScreen extends StatefulWidget {
  final CloudApiClient api;
  final String? drive;
  final Future<void> Function()? onChanged;

  const DuplicatesScreen({super.key, required this.api, this.drive, this.onChanged});

  @override
  State<DuplicatesScreen> createState() => _DuplicatesScreenState();
}

class _DuplicatesScreenState extends State<DuplicatesScreen> with SingleTickerProviderStateMixin {
  late final TabController _tabCtrl;

  // Exact Files (SHA-256) tab state
  bool _loadingExact = true;
  bool _resolvingExact = false;
  List<dynamic> _exactGroups = [];
  final Set<String> _selectedExactKeys = {}; // "$drive||$rel_path"
  String? _exactError;

  // Same Song (Music) tab state
  bool _loadingMusic = true;
  bool _resolvingMusic = false;
  List<dynamic> _musicGroups = [];
  final Map<String, int> _keepTrackByGroup = {}; // group_key -> keep_track_id
  final Set<int> _selectedTrashTrackIds = {};
  String? _musicError;

  @override
  void initState() {
    super.initState();
    _tabCtrl = TabController(length: 2, vsync: this);
    _tabCtrl.addListener(() {
      if (mounted) setState(() {});
    });
    _scanExact();
    _scanMusic();
  }

  @override
  void dispose() {
    _tabCtrl.dispose();
    super.dispose();
  }

  String _keyOf(Map<String, dynamic> f) => '${f['drive']}||${f['rel_path']}';

  Future<void> _scanExact() async {
    setState(() {
      _loadingExact = true;
      _exactError = null;
      _selectedExactKeys.clear();
    });
    try {
      final data = await widget.api.getDuplicates(drive: widget.drive);
      if (mounted) {
        setState(() => _exactGroups = (data['groups'] as List<dynamic>?) ?? []);
      }
    } catch (e) {
      if (mounted) setState(() => _exactError = e.toString());
    } finally {
      if (mounted) setState(() => _loadingExact = false);
    }
  }

  Future<void> _scanMusic() async {
    setState(() {
      _loadingMusic = true;
      _musicError = null;
      _selectedTrashTrackIds.clear();
      _keepTrackByGroup.clear();
    });
    try {
      final data = await widget.api.getSimilarMusicDuplicates(drive: widget.drive);
      if (mounted) {
        final groups = (data['groups'] as List<dynamic>?) ?? [];
        for (final g in groups) {
          final gm = g as Map<String, dynamic>;
          final gk = gm['group_key'] as String? ?? '';
          final tracks = (gm['tracks'] as List<dynamic>?) ?? [];
          if (gk.isNotEmpty && tracks.isNotEmpty) {
            _keepTrackByGroup[gk] = (tracks.first as Map<String, dynamic>)['id'] as int;
          }
        }
        setState(() => _musicGroups = groups);
      }
    } catch (e) {
      if (mounted) setState(() => _musicError = e.toString());
    } finally {
      if (mounted) setState(() => _loadingMusic = false);
    }
  }

  void _selectExtraCopies() {
    if (_tabCtrl.index == 0) {
      setState(() {
        _selectedExactKeys.clear();
        for (final g in _exactGroups) {
          final files = (g['files'] as List<dynamic>?) ?? [];
          for (int i = 1; i < files.length; i++) {
            _selectedExactKeys.add(_keyOf(files[i] as Map<String, dynamic>));
          }
        }
      });
    } else {
      setState(() {
        _selectedTrashTrackIds.clear();
        for (final g in _musicGroups) {
          final gm = g as Map<String, dynamic>;
          final gk = gm['group_key'] as String? ?? '';
          final tracks = (gm['tracks'] as List<dynamic>?) ?? [];
          if (tracks.isEmpty) continue;
          final keepId = _keepTrackByGroup[gk] ?? ((tracks.first as Map<String, dynamic>)['id'] as int);
          _keepTrackByGroup[gk] = keepId;
          for (final t in tracks) {
            final tid = (t as Map<String, dynamic>)['id'] as int;
            if (tid != keepId) {
              _selectedTrashTrackIds.add(tid);
            }
          }
        }
      });
    }
  }

  Future<void> _moveExactToTrash() async {
    if (_selectedExactKeys.isEmpty) return;
    final hashByKey = <String, String>{};
    for (final g in _exactGroups) {
      final sha = (g['hash'] as String?) ?? '';
      for (final f in (g['files'] as List<dynamic>? ?? [])) {
        final fm = f as Map<String, dynamic>;
        hashByKey[_keyOf(fm)] = sha;
      }
    }
    final payload = _selectedExactKeys.map((k) {
      final parts = k.split('||');
      final item = <String, String>{'drive': parts[0], 'rel_path': parts[1]};
      final sha = hashByKey[k];
      if (sha != null && sha.isNotEmpty) item['hash'] = sha;
      return item;
    }).toList();

    setState(() => _resolvingExact = true);
    try {
      final trashed = await widget.api.resolveDuplicates(payload);
      await widget.onChanged?.call();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Moved $trashed duplicate(s) to Recycle Bin'), behavior: SnackBarBehavior.floating),
        );
      }
      await _scanExact();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed: $e'), behavior: SnackBarBehavior.floating),
        );
      }
    } finally {
      if (mounted) setState(() => _resolvingExact = false);
    }
  }

  Future<void> _moveMusicToTrash() async {
    if (_selectedTrashTrackIds.isEmpty) return;
    setState(() => _resolvingMusic = true);
    int totalTrashed = 0;
    try {
      for (final g in _musicGroups) {
        final gm = g as Map<String, dynamic>;
        final gk = gm['group_key'] as String? ?? '';
        final tracks = (gm['tracks'] as List<dynamic>?) ?? [];
        if (tracks.isEmpty) continue;
        final groupIds = tracks.map((t) => (t as Map<String, dynamic>)['id'] as int).toList();
        final toTrash = groupIds.where((id) => _selectedTrashTrackIds.contains(id)).toList();
        if (toTrash.isEmpty) continue;
        final keepId = _keepTrackByGroup[gk] ?? groupIds.firstWhere((id) => !toTrash.contains(id), orElse: () => groupIds.first);
        final filteredTrash = toTrash.where((id) => id != keepId).toList();
        if (filteredTrash.isEmpty) continue;
        totalTrashed += await widget.api.resolveSimilarMusicDuplicates(
          keepTrackId: keepId,
          trashTrackIds: filteredTrash,
        );
      }
      await widget.onChanged?.call();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Moved $totalTrashed extra song(s) to Recycle Bin & merged stats'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      await _scanMusic();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed: $e'), behavior: SnackBarBehavior.floating),
        );
      }
    } finally {
      if (mounted) setState(() => _resolvingMusic = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isExactTab = _tabCtrl.index == 0;
    final hasItems = isExactTab ? _exactGroups.isNotEmpty : _musicGroups.isNotEmpty;
    final isLoading = isExactTab ? _loadingExact : _loadingMusic;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Duplicates'),
        actions: [
          if (hasItems)
            TextButton(
              onPressed: _selectExtraCopies,
              child: const Text('Select Extra Copies'),
            ),
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: isLoading ? null : (isExactTab ? _scanExact : _scanMusic),
          ),
        ],
        bottom: TabBar(
          controller: _tabCtrl,
          tabs: [
            Tab(text: 'Exact Files (SHA-256) (${_exactGroups.length})'),
            Tab(text: 'Same Song (Music) (${_musicGroups.length})'),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabCtrl,
        children: [
          _buildExactTab(),
          _buildMusicTab(),
        ],
      ),
    );
  }

  Widget _buildExactTab() {
    if (_loadingExact) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(),
            SizedBox(height: 12),
            Text('Scanning byte sizes & SHA-256 hashes...', style: TextStyle(color: Colors.white60, fontSize: 13)),
          ],
        ),
      );
    }
    if (_exactError != null) {
      return Center(child: Text(_exactError!, style: const TextStyle(color: Colors.redAccent)));
    }
    if (_exactGroups.isEmpty) {
      return const Center(
        child: Text('No exact-hash duplicates found', style: TextStyle(color: Colors.white54)),
      );
    }
    return Column(
      children: [
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.fromLTRB(14, 8, 14, 24),
            itemCount: _exactGroups.length,
            itemBuilder: (_, idx) {
              final g = _exactGroups[idx] as Map<String, dynamic>;
              final files = (g['files'] as List<dynamic>?) ?? [];
              final size = (g['size_bytes'] as int?) ?? 0;
              final rawHash = (g['hash'] as String?) ?? '';
              final hashShort = rawHash.length >= 12 ? rawHash.substring(0, 12) : rawHash;
              return Card(
                margin: const EdgeInsets.only(bottom: 12),
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${files.length} identical copies • ${AppFormatters.fmtBytes(size)} • SHA256:$hashShort',
                        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppColors.accent),
                      ),
                      const SizedBox(height: 6),
                      ...files.map((f) {
                        final fm = f as Map<String, dynamic>;
                        final k = _keyOf(fm);
                        final checked = _selectedExactKeys.contains(k);
                        return CheckboxListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          value: checked,
                          title: Text(fm['title'] as String? ?? '', maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: Text('${fm['drive']}/${fm['rel_path']}\nModified: ${fm['modified_at']}', style: const TextStyle(fontSize: 11)),
                          onChanged: (v) {
                            setState(() {
                              if (v == true) {
                                _selectedExactKeys.add(k);
                              } else {
                                _selectedExactKeys.remove(k);
                              }
                            });
                          },
                        );
                      }),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
        if (_selectedExactKeys.isNotEmpty)
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 14),
              child: SizedBox(
                width: double.infinity,
                height: 46,
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(backgroundColor: Colors.orangeAccent, foregroundColor: Colors.black),
                  onPressed: _resolvingExact ? null : _moveExactToTrash,
                  icon: const Icon(Icons.delete_outline),
                  label: Text(_resolvingExact
                      ? 'Moving to Recycle Bin...'
                      : 'Move Selected to Trash (${_selectedExactKeys.length})'),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildMusicTab() {
    if (_loadingMusic) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(),
            SizedBox(height: 12),
            Text('Scanning music library for same-song copies...', style: TextStyle(color: Colors.white60, fontSize: 13)),
          ],
        ),
      );
    }
    if (_musicError != null) {
      return Center(child: Text(_musicError!, style: const TextStyle(color: Colors.redAccent)));
    }
    if (_musicGroups.isEmpty) {
      return const Center(
        child: Text('No same-song music duplicates found', style: TextStyle(color: Colors.white54)),
      );
    }
    return Column(
      children: [
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.fromLTRB(14, 8, 14, 24),
            itemCount: _musicGroups.length,
            itemBuilder: (_, idx) {
              final g = _musicGroups[idx] as Map<String, dynamic>;
              final gk = g['group_key'] as String? ?? '';
              final title = g['title'] as String? ?? 'Unknown';
              final artist = g['artist'] as String? ?? 'Unknown Artist';
              final tracks = (g['tracks'] as List<dynamic>?) ?? [];
              final keepId = _keepTrackByGroup[gk] ?? ((tracks.first as Map<String, dynamic>)['id'] as int);

              return Card(
                margin: const EdgeInsets.only(bottom: 12),
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '$title — $artist (${tracks.length} copies)',
                        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: AppColors.accent),
                      ),
                      const SizedBox(height: 6),
                      ...tracks.map((t) {
                        final tm = t as Map<String, dynamic>;
                        final tid = tm['id'] as int;
                        final isKeep = tid == keepId;
                        final checked = _selectedTrashTrackIds.contains(tid);
                        final size = (tm['file_size'] as num?)?.toInt() ?? 0;
                        final dur = (tm['duration'] as num?)?.toDouble() ?? 0.0;
                        final plays = (tm['plays'] as num?)?.toInt() ?? 0;
                        return CheckboxListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          value: checked,
                          title: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  tm['filename'] as String? ?? '',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              if (isKeep)
                                Container(
                                  margin: const EdgeInsets.only(left: 6),
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                  decoration: BoxDecoration(
                                    color: AppColors.green.withValues(alpha: 0.2),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: const Text('KEEP', style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: AppColors.green)),
                                ),
                            ],
                          ),
                          subtitle: Text(
                            '${tm['drive']}/${tm['rel_path']}\n${AppFormatters.fmtBytes(size)} • ${dur.round()}s • $plays plays',
                            style: const TextStyle(fontSize: 11),
                          ),
                          onChanged: isKeep
                              ? null
                              : (v) {
                                  setState(() {
                                    if (v == true) {
                                      _selectedTrashTrackIds.add(tid);
                                    } else {
                                      _selectedTrashTrackIds.remove(tid);
                                    }
                                  });
                                },
                        );
                      }),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
        if (_selectedTrashTrackIds.isNotEmpty)
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 14),
              child: SizedBox(
                width: double.infinity,
                height: 46,
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(backgroundColor: Colors.orangeAccent, foregroundColor: Colors.black),
                  onPressed: _resolvingMusic ? null : _moveMusicToTrash,
                  icon: const Icon(Icons.delete_outline),
                  label: Text(_resolvingMusic
                      ? 'Moving to Recycle Bin...'
                      : 'Move Selected to Trash (${_selectedTrashTrackIds.length})'),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
