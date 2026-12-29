import 'dart:async';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/api_client.dart';
import '../services/audio_controller.dart';
import '../widgets/auth_network_image.dart';
import 'books_screen.dart';
import 'documents_screen.dart';
import 'videos_screen.dart';

class GlobalSearchScreen extends StatefulWidget {
  final CloudApiClient api;
  final AudioController audio;
  final void Function(String drive, String folderPath) onJumpToFolder;

  const GlobalSearchScreen({
    super.key,
    required this.api,
    required this.audio,
    required this.onJumpToFolder,
  });

  @override
  State<GlobalSearchScreen> createState() => _GlobalSearchScreenState();
}

class _GlobalSearchScreenState extends State<GlobalSearchScreen> {
  static const _historyPrefKey = 'nodecloud_search_history_v1';

  final TextEditingController _ctrl = TextEditingController();
  Timer? _debounce;
  bool _loading = false;
  Map<String, dynamic> _results = {};
  String? _error;

  List<String> _history = [];
  List<String> _drives = [];
  String? _filterType;
  String? _filterDrive;
  String _datePreset = 'any'; // any | 7d | 30d | year | custom
  String? _customYear;
  String _sizePreset = 'any'; // any | gt10m | gt100m | gt1g | lt5m
  bool _fuzzy = true;
  int _searchSeq = 0;
  Map<String, dynamic>? _indexStatus;

  @override
  void initState() {
    super.initState();
    _loadHistory();
    _loadDrives();
    _loadSearchStatus();
  }

  Future<void> _loadSearchStatus() async {
    try {
      final st = await widget.api.getSearchStatus();
      if (mounted) setState(() => _indexStatus = st);
    } catch (_) {}
  }

  Future<void> _loadHistory() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = prefs.getStringList(_historyPrefKey) ?? [];
      if (mounted) setState(() => _history = list);
    } catch (_) {}
  }

  Future<void> _saveHistoryQuery(String q) async {
    final clean = q.trim();
    if (clean.isEmpty) return;
    final next = [clean, ..._history.where((e) => e.toLowerCase() != clean.toLowerCase())];
    if (next.length > 15) next.removeRange(15, next.length);
    setState(() => _history = next);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_historyPrefKey, next);
    } catch (_) {}
  }

  Future<void> _removeHistoryItem(String q) async {
    final next = _history.where((e) => e != q).toList();
    setState(() => _history = next);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_historyPrefKey, next);
    } catch (_) {}
  }

  Future<void> _clearHistory() async {
    setState(() => _history = []);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_historyPrefKey);
    } catch (_) {}
  }

  Future<void> _loadDrives() async {
    try {
      final list = await widget.api.getStorage();
      if (!mounted) return;
      setState(() {
        _drives = list.map((d) => (d['drive'] as String?) ?? '').where((s) => s.isNotEmpty).toList();
      });
    } catch (_) {}
  }

  bool get _hasActiveFilters =>
      _filterType != null || _filterDrive != null || _datePreset != 'any' || _sizePreset != 'any';

  (String?, String?) _dateRange() {
    final now = DateTime.now();
    String fmt(DateTime d) =>
        '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
    switch (_datePreset) {
      case '7d':
        return (fmt(now.subtract(const Duration(days: 7))), null);
      case '30d':
        return (fmt(now.subtract(const Duration(days: 30))), null);
      case 'year':
        return ('${now.year}-01-01', '${now.year}-12-31');
      case 'custom':
        if (_customYear != null && _customYear!.length == 4) {
          return ('$_customYear-01-01', '$_customYear-12-31');
        }
        return (null, null);
      default:
        return (null, null);
    }
  }

  (int?, int?) _sizeRange() {
    switch (_sizePreset) {
      case 'gt10m':
        return (10 * 1024 * 1024, null);
      case 'gt100m':
        return (100 * 1024 * 1024, null);
      case 'gt1g':
        return (1024 * 1024 * 1024, null);
      case 'lt5m':
        return (null, 5 * 1024 * 1024);
      default:
        return (null, null);
    }
  }

  void _onChanged(String val) {
    _debounce?.cancel();
    if (val.trim().isEmpty && !_hasActiveFilters) {
      setState(() {
        _results = {};
        _loading = false;
        _error = null;
      });
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 300), () => _runSearch(val.trim()));
  }

  Future<void> _runSearch(String q, {bool saveToHistory = false}) async {
    if (q.isEmpty && !_hasActiveFilters) return;
    final seq = ++_searchSeq;
    if (saveToHistory && q.isNotEmpty) {
      unawaited(_saveHistoryQuery(q));
    }
    final (dFrom, dTo) = _dateRange();
    final (minSz, maxSz) = _sizeRange();

    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final data = await widget.api.globalSearch(
        q,
        category: 'all',
        page: 1,
        limit: 20,
        drive: _filterDrive,
        type: _filterType,
        dateFrom: dFrom,
        dateTo: dTo,
        minSize: minSz,
        maxSize: maxSz,
        fuzzy: _fuzzy,
      );
      if (!mounted || seq != _searchSeq) return;
      setState(() {
        _results = data;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || seq != _searchSeq) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  void _clearFilters() {
    setState(() {
      _filterType = null;
      _filterDrive = null;
      _datePreset = 'any';
      _customYear = null;
      _sizePreset = 'any';
    });
    if (_ctrl.text.trim().isNotEmpty) {
      _runSearch(_ctrl.text.trim());
    } else {
      setState(() => _results = {});
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final folders = (_results['folders'] as List<dynamic>?) ?? [];
    final tracks = (_results['tracks'] as List<dynamic>?) ?? [];
    final videos = (_results['videos'] as List<dynamic>?) ?? [];
    final photos = (_results['photos'] as List<dynamic>?) ?? [];
    final books = (_results['books'] as List<dynamic>?) ?? [];
    final documents = (_results['documents'] as List<dynamic>?) ?? [];
    final totals = (_results['totals'] as Map<String, dynamic>?) ?? {};
    final hasMore = (_results['has_more'] as Map<String, dynamic>?) ?? {};
    final hasAny = folders.isNotEmpty ||
        tracks.isNotEmpty ||
        videos.isNotEmpty ||
        photos.isNotEmpty ||
        books.isNotEmpty ||
        documents.isNotEmpty;
    final showIdle = _ctrl.text.trim().isEmpty && !_hasActiveFilters;

    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: TextField(
          controller: _ctrl,
          autofocus: true,
          textInputAction: TextInputAction.search,
          decoration: const InputDecoration(
            hintText: 'Search files, folders, docs, media...',
            border: InputBorder.none,
          ),
          onChanged: _onChanged,
          onSubmitted: (v) => _runSearch(v.trim(), saveToHistory: true),
        ),
        actions: [
          if (_ctrl.text.isNotEmpty)
            IconButton(
              icon: const Icon(Icons.clear),
              onPressed: () {
                _ctrl.clear();
                _onChanged('');
              },
            ),
        ],
      ),
      body: Column(
        children: [
          _buildFilterStrip(),
          if (_indexStatus != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Row(
                children: [
                  Icon(
                    _indexStatus!['indexing_in_progress'] == true
                        ? Icons.sync_rounded
                        : Icons.bolt_rounded,
                    size: 13,
                    color: Colors.white38,
                  ),
                  const SizedBox(width: 5),
                  Text(
                    _indexStatus!['indexing_in_progress'] == true
                        ? 'Indexing files in background...'
                        : '${_indexStatus!['indexed_count'] ?? 0} items indexed',
                    style: const TextStyle(fontSize: 11, color: Colors.white38),
                  ),
                ],
              ),
            ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error != null
                    ? Center(child: Text(_error!, style: const TextStyle(color: Colors.redAccent)))
                    : showIdle
                        ? _buildIdleView()
                        : !hasAny
                            ? const Center(child: Text('No results found', style: TextStyle(color: Colors.white54)))
                            : ListView(
                                padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                                children: [
                                  if (folders.isNotEmpty) ...[
                                    _sectionHeader('FOLDERS', totals['folders'] ?? folders.length, hasMore['folders'] == true, 'folders'),
                                    ...folders.map((f) => _buildTile('folders', f as Map<String, dynamic>, folders)),
                                  ],
                                  if (documents.isNotEmpty) ...[
                                    _sectionHeader('DOCUMENTS', totals['documents'] ?? documents.length, hasMore['documents'] == true, 'documents'),
                                    ...documents.map((d) => _buildTile('documents', d as Map<String, dynamic>, documents)),
                                  ],
                                  if (tracks.isNotEmpty) ...[
                                    _sectionHeader('MUSIC', totals['music'] ?? tracks.length, hasMore['music'] == true, 'music'),
                                    ...tracks.map((t) => _buildTile('music', t as Map<String, dynamic>, tracks)),
                                  ],
                                  if (videos.isNotEmpty) ...[
                                    _sectionHeader('VIDEOS', totals['videos'] ?? videos.length, hasMore['videos'] == true, 'videos'),
                                    ...videos.map((v) => _buildTile('videos', v as Map<String, dynamic>, videos)),
                                  ],
                                  if (photos.isNotEmpty) ...[
                                    _sectionHeader('PHOTOS & FILES', totals['photos'] ?? photos.length, hasMore['photos'] == true, 'photos'),
                                    ...photos.map((p) => _buildTile('photos', p as Map<String, dynamic>, photos)),
                                  ],
                                  if (books.isNotEmpty) ...[
                                    _sectionHeader('BOOKS', totals['books'] ?? books.length, hasMore['books'] == true, 'books'),
                                    ...books.map((b) => _buildTile('books', b as Map<String, dynamic>, books)),
                                  ],
                                ],
                              ),
          ),
        ],
      ),
    );
  }

  Widget _buildFilterStrip() {
    const typeLabels = {
      null: 'All Types',
      'folder': 'Folders',
      'photo': 'Photos',
      'music': 'Music',
      'video': 'Videos',
      'book': 'Books',
      'document': 'Documents',
    };
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(14, 4, 14, 8),
      child: Row(
        children: [
          PopupMenuButton<String?>(
            onSelected: (v) {
              setState(() => _filterType = v);
              _runSearch(_ctrl.text.trim());
            },
            itemBuilder: (_) => typeLabels.entries
                .map((e) => PopupMenuItem<String?>(value: e.key, child: Text(e.value)))
                .toList(),
            child: Chip(
              avatar: const Icon(Icons.category_outlined, size: 16),
              label: Text(typeLabels[_filterType] ?? 'Type', style: const TextStyle(fontSize: 12)),
            ),
          ),
          const SizedBox(width: 6),
          if (_drives.isNotEmpty) ...[
            PopupMenuButton<String?>(
              onSelected: (v) {
                setState(() => _filterDrive = v);
                _runSearch(_ctrl.text.trim());
              },
              itemBuilder: (_) => [
                const PopupMenuItem<String?>(value: null, child: Text('All Drives')),
                ..._drives.map((d) => PopupMenuItem<String?>(value: d, child: Text(d))),
              ],
              child: Chip(
                avatar: const Icon(Icons.storage_outlined, size: 16),
                label: Text(_filterDrive ?? 'All Drives', style: const TextStyle(fontSize: 12)),
              ),
            ),
            const SizedBox(width: 6),
          ],
          PopupMenuButton<String>(
            onSelected: (v) async {
              if (v == 'custom') {
                final yrCtrl = TextEditingController(text: _customYear ?? '${DateTime.now().year}');
                final ok = await showDialog<bool>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    title: const Text('Filter by Year'),
                    content: TextField(
                      controller: yrCtrl,
                      keyboardType: TextInputType.number,
                      maxLength: 4,
                      decoration: const InputDecoration(hintText: 'YYYY (e.g. 2025)'),
                    ),
                    actions: [
                      TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
                      FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Apply')),
                    ],
                  ),
                );
                if (ok == true && yrCtrl.text.trim().length == 4) {
                  setState(() {
                    _datePreset = 'custom';
                    _customYear = yrCtrl.text.trim();
                  });
                  _runSearch(_ctrl.text.trim());
                }
                return;
              }
              setState(() => _datePreset = v);
              _runSearch(_ctrl.text.trim());
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'any', child: Text('Any time')),
              PopupMenuItem(value: '7d', child: Text('Last 7 days')),
              PopupMenuItem(value: '30d', child: Text('Last 30 days')),
              PopupMenuItem(value: 'year', child: Text('This year')),
              PopupMenuItem(value: 'custom', child: Text('Custom year...')),
            ],
            child: Chip(
              avatar: const Icon(Icons.date_range_outlined, size: 16),
              label: Text(
                _datePreset == 'any'
                    ? 'Date'
                    : _datePreset == 'custom'
                        ? (_customYear ?? 'Year')
                        : _datePreset.toUpperCase(),
                style: const TextStyle(fontSize: 12),
              ),
            ),
          ),
          const SizedBox(width: 6),
          PopupMenuButton<String>(
            onSelected: (v) {
              setState(() => _sizePreset = v);
              _runSearch(_ctrl.text.trim());
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'any', child: Text('Any size')),
              PopupMenuItem(value: 'gt10m', child: Text('> 10 MB')),
              PopupMenuItem(value: 'gt100m', child: Text('> 100 MB')),
              PopupMenuItem(value: 'gt1g', child: Text('> 1 GB')),
              PopupMenuItem(value: 'lt5m', child: Text('< 5 MB')),
            ],
            child: Chip(
              avatar: const Icon(Icons.data_usage, size: 16),
              label: Text(_sizePreset == 'any' ? 'Size' : _sizePreset, style: const TextStyle(fontSize: 12)),
            ),
          ),
          const SizedBox(width: 6),
          FilterChip(
            label: const Text('Fuzzy', style: TextStyle(fontSize: 12)),
            selected: _fuzzy,
            onSelected: (v) {
              setState(() => _fuzzy = v);
              if (_ctrl.text.trim().isNotEmpty) _runSearch(_ctrl.text.trim());
            },
          ),
          if (_hasActiveFilters) ...[
            const SizedBox(width: 6),
            ActionChip(
              avatar: const Icon(Icons.close, size: 15),
              label: const Text('Clear filters', style: TextStyle(fontSize: 12)),
              onPressed: _clearFilters,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildIdleView() {
    const tips = ['type:video', 'type:doc', 'year:2026', 'size:>50mb'];
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
      children: [
        const Text('QUICK QUERY TIPS', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: Color(0xFF38BDF8), letterSpacing: 1.0)),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: tips.map((t) {
            return ActionChip(
              label: Text(t, style: const TextStyle(fontSize: 12)),
              onPressed: () {
                _ctrl.text = '$t ';
                _ctrl.selection = TextSelection.collapsed(offset: _ctrl.text.length);
                _runSearch(_ctrl.text.trim());
              },
            );
          }).toList(),
        ),
        if (_history.isNotEmpty) ...[
          const SizedBox(height: 18),
          Row(
            children: [
              const Text('RECENT SEARCHES', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: Color(0xFF38BDF8), letterSpacing: 1.0)),
              const Spacer(),
              TextButton(onPressed: _clearHistory, child: const Text('Clear all', style: TextStyle(fontSize: 12))),
            ],
          ),
          ..._history.map((q) {
            return ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.history, size: 18, color: Colors.white54),
              title: Text(q, maxLines: 1, overflow: TextOverflow.ellipsis),
              trailing: IconButton(
                icon: const Icon(Icons.close, size: 16, color: Colors.white54),
                onPressed: () => _removeHistoryItem(q),
              ),
              onTap: () {
                _ctrl.text = q;
                _ctrl.selection = TextSelection.collapsed(offset: q.length);
                _runSearch(q);
              },
            );
          }),
        ],
      ],
    );
  }

  Widget _sectionHeader(String title, dynamic totalCount, bool hasMore, String categoryKey) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 14, 4, 6),
      child: Row(
        children: [
          Text(
            '$title ($totalCount)',
            style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: Color(0xFF38BDF8), letterSpacing: 1.0),
          ),
          const Spacer(),
          if (hasMore)
            TextButton(
              onPressed: () => _openCategoryAll(title, categoryKey),
              child: const Text('View all', style: TextStyle(fontSize: 12)),
            ),
        ],
      ),
    );
  }

  void _openCategoryAll(String title, String categoryKey) {
    final (dFrom, dTo) = _dateRange();
    final (minSz, maxSz) = _sizeRange();
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => _CategorySearchPage(
          api: widget.api,
          audio: widget.audio,
          title: title,
          category: categoryKey,
          query: _ctrl.text.trim(),
          drive: _filterDrive,
          type: _filterType,
          dateFrom: dFrom,
          dateTo: dTo,
          minSize: minSz,
          maxSize: maxSz,
          fuzzy: _fuzzy,
          onJumpToFolder: widget.onJumpToFolder,
        ),
      ),
    );
  }

  Widget _buildTile(String cat, Map<String, dynamic> m, List<dynamic> list) {
    final isFuzzy = m['fuzzy_match'] == true;
    Widget? trailing = isFuzzy
        ? Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(color: Colors.white10, borderRadius: BorderRadius.circular(8)),
            child: const Text('Fuzzy', style: TextStyle(fontSize: 10, color: Colors.white70)),
          )
        : null;

    if (cat == 'folders') {
      final rel = (m['rel_path'] as String?) ?? '';
      final drv = (m['drive'] as String?) ?? '';
      return ListTile(
        leading: const Icon(Icons.folder_rounded, color: Color(0xFFF59E0B)),
        title: Text(m['name'] as String? ?? '', maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text('$drv/$rel'),
        trailing: trailing,
        onTap: () {
          unawaited(_saveHistoryQuery(_ctrl.text.trim()));
          Navigator.pop(context);
          widget.onJumpToFolder(drv, rel);
        },
      );
    }
    if (cat == 'documents') {
      final rel = (m['rel_path'] as String?) ?? '';
      final snippet = (m['snippet'] as String?) ?? '';
      return ListTile(
        leading: const Icon(Icons.description_outlined, color: Color(0xFF38BDF8)),
        title: Text(m['filename'] as String? ?? '', maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${m['drive']}/$rel', maxLines: 1, overflow: TextOverflow.ellipsis),
            if (snippet.isNotEmpty)
              Text(snippet, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11, color: Colors.white60)),
          ],
        ),
        trailing: trailing,
        onTap: () {
          unawaited(_saveHistoryQuery(_ctrl.text.trim()));
          Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => DocumentsScreen(
                api: widget.api,
                initialDrive: m['drive'] as String?,
                initialPath: rel,
              ),
            ),
          );
        },
      );
    }
    if (cat == 'music') {
      return ListTile(
        leading: ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: AuthNetworkImage(
            url: widget.api.musicCoverUrl(m['id'] as int),
            api: widget.api,
            width: 44,
            height: 44,
            fit: BoxFit.cover,
            errorWidget: (_, _, _) => const Icon(Icons.music_note),
          ),
        ),
        title: Text(m['title'] as String? ?? '', maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text('${m['artist'] ?? 'Unknown'} • ${m['album'] ?? ''}'),
        trailing: trailing,
        onTap: () {
          unawaited(_saveHistoryQuery(_ctrl.text.trim()));
          widget.audio.playFromQueue(m, list);
        },
      );
    }
    if (cat == 'videos') {
      return ListTile(
        leading: ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: AuthNetworkImage(
            url: widget.api.videoThumbnailUrl(m['id'] as int),
            api: widget.api,
            width: 64,
            height: 40,
            fit: BoxFit.cover,
            errorWidget: (_, _, _) => const Icon(Icons.movie_outlined),
          ),
        ),
        title: Text(m['title'] as String? ?? '', maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text('${m['folder_category'] ?? ''} • ${m['resolution'] ?? ''}'),
        trailing: trailing,
        onTap: () {
          unawaited(_saveHistoryQuery(_ctrl.text.trim()));
          Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => VideoDetailScreen(api: widget.api, videoId: m['id'] as int)),
          );
        },
      );
    }
    if (cat == 'photos') {
      final rel = (m['rel_path'] as String?) ?? '';
      final parent = rel.contains('/') ? rel.substring(0, rel.lastIndexOf('/')) : '';
      return ListTile(
        leading: ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: AuthNetworkImage(
            url: widget.api.photoThumbUrl(m['id'] as int),
            api: widget.api,
            width: 44,
            height: 44,
            fit: BoxFit.cover,
            errorWidget: (_, _, _) => const Icon(Icons.photo_outlined),
          ),
        ),
        title: Text(m['filename'] as String? ?? '', maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text('${m['drive']}/$rel'),
        trailing: trailing,
        onTap: () {
          unawaited(_saveHistoryQuery(_ctrl.text.trim()));
          Navigator.pop(context);
          widget.onJumpToFolder(m['drive'] as String, parent);
        },
      );
    }
    return ListTile(
      leading: const Icon(Icons.menu_book_outlined, color: Color(0xFF8B5CF6)),
      title: Text(m['title'] as String? ?? '', maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text('${m['author'] ?? 'Unknown'} • ${m['format'] ?? ''}'),
      trailing: trailing,
      onTap: () {
        unawaited(_saveHistoryQuery(_ctrl.text.trim()));
        Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => BookDetailScreen(api: widget.api, bookId: m['id'] as int)),
        );
      },
    );
  }
}

class _CategorySearchPage extends StatefulWidget {
  final CloudApiClient api;
  final AudioController audio;
  final String title;
  final String category;
  final String query;
  final String? drive;
  final String? type;
  final String? dateFrom;
  final String? dateTo;
  final int? minSize;
  final int? maxSize;
  final bool fuzzy;
  final void Function(String drive, String folderPath) onJumpToFolder;

  const _CategorySearchPage({
    required this.api,
    required this.audio,
    required this.title,
    required this.category,
    required this.query,
    required this.drive,
    required this.type,
    required this.dateFrom,
    required this.dateTo,
    required this.minSize,
    required this.maxSize,
    required this.fuzzy,
    required this.onJumpToFolder,
  });

  @override
  State<_CategorySearchPage> createState() => _CategorySearchPageState();
}

class _CategorySearchPageState extends State<_CategorySearchPage> {
  final List<dynamic> _items = [];
  int _page = 1;
  bool _hasMore = true;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _loadPage();
  }

  Future<void> _loadPage() async {
    setState(() => _loading = true);
    try {
      final res = await widget.api.globalSearch(
        widget.query,
        category: widget.category,
        page: _page,
        limit: 40,
        drive: widget.drive,
        type: widget.type,
        dateFrom: widget.dateFrom,
        dateTo: widget.dateTo,
        minSize: widget.minSize,
        maxSize: widget.maxSize,
        fuzzy: widget.fuzzy,
      );
      final respKey = widget.category == 'music' ? 'tracks' : widget.category;
      final batch = (res[respKey] as List<dynamic>?) ?? [];
      final hm = (res['has_more'] as Map<String, dynamic>?)?[widget.category] == true;
      if (mounted) {
        setState(() {
          _items.addAll(batch);
          _hasMore = hm;
          _page++;
          _loading = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text('${widget.title} (${_items.length})')),
      body: ListView.builder(
        itemCount: _items.length + (_hasMore ? 1 : 0),
        itemBuilder: (_, idx) {
          if (idx >= _items.length) {
            return Padding(
              padding: const EdgeInsets.all(16),
              child: Center(
                child: _loading
                    ? const CircularProgressIndicator()
                    : OutlinedButton(onPressed: _loadPage, child: const Text('Load more')),
              ),
            );
          }
          final m = _items[idx] as Map<String, dynamic>;
          final title = (m['title'] ?? m['filename'] ?? m['name'] ?? '') as String;
          final sub = (m['rel_path'] ?? m['file_path'] ?? '') as String;
          return ListTile(
            title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text('${m['drive'] ?? ''}/$sub', maxLines: 1, overflow: TextOverflow.ellipsis),
            onTap: () {
              if (widget.category == 'music') {
                widget.audio.playFromQueue(m, _items);
              } else if (widget.category == 'videos') {
                Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => VideoDetailScreen(api: widget.api, videoId: m['id'] as int)),
                );
              } else if (widget.category == 'books') {
                Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => BookDetailScreen(api: widget.api, bookId: m['id'] as int)),
                );
              } else if (widget.category == 'documents') {
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => DocumentsScreen(
                      api: widget.api,
                      initialDrive: m['drive'] as String?,
                      initialPath: sub,
                    ),
                  ),
                );
              } else {
                final parent = widget.category == 'folders'
                    ? sub
                    : (sub.contains('/') ? sub.substring(0, sub.lastIndexOf('/')) : '');
                Navigator.pop(context);
                Navigator.pop(context);
                widget.onJumpToFolder(m['drive'] as String, parent);
              }
            },
          );
        },
      ),
    );
  }
}
