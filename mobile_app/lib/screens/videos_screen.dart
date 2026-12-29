import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/api_client.dart';
import '../widgets/auth_network_image.dart';
import '../widgets/skeleton_loaders.dart';
import '../widgets/video_overlays.dart';

class VideosScreen extends StatefulWidget {
  final CloudApiClient api;
  final String? activeDrive;
  final VoidCallback? onBack;
  final Future<void> Function(List<PlatformFile> files)? onAddVideos;

  const VideosScreen({
    super.key,
    required this.api,
    this.activeDrive,
    this.onBack,
    this.onAddVideos,
  });

  @override
  State<VideosScreen> createState() => _VideosScreenState();
}

class _VideosScreenState extends State<VideosScreen> {
  bool _loading = true;
  bool _ffmpegAvailable = true;
  String _tabMode = 'all'; // all | series
  String _selectedCategory = '';
  String _searchQuery = '';
  List<String> _categories = [];
  List<Map<String, dynamic>> _continueWatching = [];
  List<Map<String, dynamic>> _items = [];
  List<Map<String, dynamic>> _series = [];
  int _total = 0;
  bool _loadingMore = false;
  final ScrollController _scrollCtrl = ScrollController();

  @override
  void initState() {
    super.initState();
    _loadVideos();
    _scrollCtrl.addListener(() {
      if (_scrollCtrl.position.pixels >=
          _scrollCtrl.position.maxScrollExtent - 300) {
        _loadMoreVideos();
      }
    });
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadVideos() async {
    try {
      final results = await Future.wait([
        widget.api.getVideos(
          category: _selectedCategory,
          q: _searchQuery,
          includeOffline: true,
          limit: 60,
          offset: 0,
        ),
        widget.api.getVideoSeries(includeOffline: true, q: _searchQuery),
      ]);
      final data = results[0] as Map<String, dynamic>;
      final seriesList = results[1] as List<dynamic>;
      if (!mounted) return;
      setState(() {
        _ffmpegAvailable = data['ffmpeg_available'] == true;
        _total = (data['total'] as int?) ?? 0;
        _categories = List<String>.from(data['categories'] ?? []);
        _continueWatching = (data['continue_watching'] as List<dynamic>? ?? [])
            .map((e) => Map<String, dynamic>.from(e as Map))
            .toList();
        _items = (data['items'] as List<dynamic>? ?? [])
            .map((e) => Map<String, dynamic>.from(e as Map))
            .toList();
        _series = seriesList
            .map((e) => Map<String, dynamic>.from(e as Map))
            .toList();
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _loadMoreVideos() async {
    if (_loadingMore || _items.length >= _total) return;
    _loadingMore = true;
    try {
      final data = await widget.api.getVideos(
        category: _selectedCategory,
        q: _searchQuery,
        includeOffline: true,
        limit: 60,
        offset: _items.length,
      );
      final more = (data['items'] as List<dynamic>? ?? [])
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      if (mounted && more.isNotEmpty) {
        setState(() => _items.addAll(more));
      }
    } finally {
      _loadingMore = false;
    }
  }

  String _fmtDuration(num? sec) {
    if (sec == null || sec <= 0) return '';
    final total = sec.round();
    final h = total ~/ 3600;
    final m = (total % 3600) ~/ 60;
    final s = total % 60;
    if (h > 0) {
      return '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    }
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  Future<void> _openPlayer(
    Map<String, dynamic> video, {
    List<Map<String, dynamic>>? episodes,
  }) async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => VideoPlayerScreen(
          api: widget.api,
          video: video,
          episodes: episodes ?? const [],
        ),
      ),
    );
    _loadVideos();
  }

  Future<void> _openDetail(int videoId, [Map<String, dynamic>? item]) async {
    if (item != null && item['available'] == false) {
      final drv = item['drive'] ?? '';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            item['unavailable_reason'] == 'drive_offline'
                ? 'Drive $drv is offline'
                : 'Video file is missing from storage',
          ),
        ),
      );
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => VideoDetailScreen(api: widget.api, videoId: videoId),
      ),
    );
    _loadVideos();
  }

  Future<void> _showExistingVideoPicker() async {
    List<dynamic> drives;
    try {
      drives = (await widget.api.getStorage())
          .where((d) => d is Map && d['available'] != false)
          .toList();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Could not load storage: $e')));
      }
      return;
    }
    if (drives.isEmpty || !mounted) return;

    var drive = (drives.first as Map)['drive']?.toString() ?? '';
    var path = '';
    var items = <dynamic>[];
    var loading = false;
    String? error;
    late StateSetter updateSheet;

    Future<void> loadFolder() async {
      updateSheet(() {
        loading = true;
        error = null;
      });
      try {
        final page = await widget.api.getFilesPage(drive, path, limit: 300);
        updateSheet(() {
          items = (page['items'] as List<dynamic>? ?? []);
          loading = false;
        });
      } catch (e) {
        updateSheet(() {
          loading = false;
          error = e.toString();
        });
      }
    }

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF141418),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          updateSheet = setSheetState;
          if (items.isEmpty && !loading && error == null) {
            WidgetsBinding.instance.addPostFrameCallback((_) => loadFolder());
          }
          final folders = items
              .where((e) => e is Map && e['type'] == 'folder')
              .toList();
          final videos = items
              .where((e) => e is Map && e['type'] == 'video')
              .toList();
          return SafeArea(
            child: SizedBox(
              height: MediaQuery.of(ctx).size.height * 0.78,
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                    child: Row(
                      children: [
                        IconButton(
                          icon: const Icon(Icons.arrow_back),
                          onPressed: path.isEmpty
                              ? null
                              : () {
                                  final parts = path.split('/')..removeLast();
                                  updateSheet(() => path = parts.join('/'));
                                  loadFolder();
                                },
                        ),
                        const SizedBox(width: 4),
                        const Expanded(
                          child: Text(
                            'Add video from storage',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        DropdownButton<String>(
                          value: drive,
                          dropdownColor: const Color(0xFF24242A),
                          items: drives
                              .map(
                                (d) => DropdownMenuItem<String>(
                                  value: (d as Map)['drive'].toString(),
                                  child: Text((d)['drive'].toString()),
                                ),
                              )
                              .toList(),
                          onChanged: (value) {
                            if (value == null) return;
                            updateSheet(() {
                              drive = value;
                              path = '';
                              items = [];
                            });
                            loadFolder();
                          },
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 18,
                      vertical: 4,
                    ),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        '$drive/${path.isEmpty ? '' : '$path/'}',
                        style: const TextStyle(
                          color: Colors.white54,
                          fontSize: 12,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  const Divider(height: 1),
                  Expanded(
                    child: loading
                        ? const Center(child: CircularProgressIndicator())
                        : error != null
                        ? Center(
                            child: Text(
                              error!,
                              style: const TextStyle(color: Colors.redAccent),
                            ),
                          )
                        : ListView(
                            children: [
                              for (final item in folders)
                                ListTile(
                                  leading: const Icon(
                                    Icons.folder_outlined,
                                    color: Colors.amber,
                                  ),
                                  title: Text(
                                    item['name'].toString(),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  trailing: const Icon(Icons.chevron_right),
                                  onTap: () {
                                    updateSheet(
                                      () => path = item['relative_path']
                                          .toString(),
                                    );
                                    loadFolder();
                                  },
                                ),
                              for (final item in videos)
                                ListTile(
                                  leading: const Icon(
                                    Icons.movie_outlined,
                                    color: Color(0xFF38BDF8),
                                  ),
                                  title: Text(
                                    item['name'].toString(),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: Text(
                                    item['relative_path'].toString(),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  trailing: const Icon(
                                    Icons.add_circle_outline,
                                    color: Color(0xFF38BDF8),
                                  ),
                                  onTap: () async {
                                    try {
                                      await widget.api.addExistingVideo(
                                        drive,
                                        item['relative_path'].toString(),
                                      );
                                      if (!ctx.mounted) return;
                                      Navigator.pop(ctx);
                                      await _loadVideos();
                                      if (mounted) {
                                        ScaffoldMessenger.of(
                                          context,
                                        ).showSnackBar(
                                          SnackBar(
                                            content: Text(
                                              'Added ${item['name']} to Media',
                                            ),
                                          ),
                                        );
                                      }
                                    } catch (e) {
                                      if (ctx.mounted) {
                                        ScaffoldMessenger.of(ctx).showSnackBar(
                                          SnackBar(
                                            content: Text(
                                              'Could not add video: $e',
                                            ),
                                          ),
                                        );
                                      }
                                    }
                                  },
                                ),
                              if (folders.isEmpty && videos.isEmpty)
                                const Padding(
                                  padding: EdgeInsets.all(24),
                                  child: Center(
                                    child: Text(
                                      'No videos in this folder',
                                      style: TextStyle(color: Colors.white54),
                                    ),
                                  ),
                                ),
                            ],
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

  void _openSeriesPicker(Map<String, dynamic> series) {
    final seasons = (series['seasons'] as List<dynamic>? ?? [])
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF141418),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) => DraggableScrollableSheet(
        initialChildSize: 0.72,
        maxChildSize: 0.92,
        minChildSize: 0.4,
        expand: false,
        builder: (_, ctrl) => ListView(
          controller: ctrl,
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 24),
          children: [
            Text(
              series['series_name'] as String? ?? 'Series',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 20,
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '${series['season_count']} seasons • ${series['episode_count']} episodes',
              style: const TextStyle(color: Colors.white60, fontSize: 12),
            ),
            const SizedBox(height: 14),
            for (final s in seasons) ...[
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  'Season ${s['season_number']}',
                  style: const TextStyle(
                    color: Color(0xFFE50914),
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              for (final ep in (s['episodes'] as List<dynamic>? ?? [])) ...[
                Builder(
                  builder: (_) {
                    final em = Map<String, dynamic>.from(ep as Map);
                    final avail = em['available'] != false;
                    final dur = ((em['duration'] as num?) ?? 0).toDouble();
                    final pos = ((em['resume_position_seconds'] as num?) ?? 0)
                        .toDouble();
                    final prog = dur > 0 ? (pos / dur).clamp(0.0, 1.0) : 0.0;
                    final epNum = em['episode_number'];
                    final epTitle =
                        (em['episode_title'] as String?)?.isNotEmpty == true
                        ? em['episode_title'] as String
                        : (em['title'] as String? ?? '');
                    return Opacity(
                      opacity: avail ? 1.0 : 0.45,
                      child: ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: AuthNetworkImage(
                            url: widget.api.videoThumbnailUrl(em['id'] as int),
                            api: widget.api,
                            width: 84,
                            height: 48,
                            fit: BoxFit.cover,
                            errorWidget: (_, _, _) => Container(
                              width: 84,
                              height: 48,
                              color: Colors.white10,
                            ),
                          ),
                        ),
                        title: Text(
                          '${epNum != null ? 'E${epNum.toString().padLeft(2, '0')} • ' : ''}$epTitle',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        subtitle: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              avail
                                  ? _fmtDuration(em['duration'] as num?)
                                  : 'Drive ${em['drive']} offline',
                              style: TextStyle(
                                color: avail
                                    ? Colors.white54
                                    : Colors.orangeAccent,
                                fontSize: 11,
                              ),
                            ),
                            if (prog > 0.02) ...[
                              const SizedBox(height: 4),
                              LinearProgressIndicator(
                                value: prog,
                                minHeight: 2.5,
                                backgroundColor: Colors.white12,
                                valueColor: const AlwaysStoppedAnimation(
                                  Color(0xFFE50914),
                                ),
                              ),
                            ],
                          ],
                        ),
                        trailing: Icon(
                          avail ? Icons.play_arrow_rounded : Icons.cloud_off,
                          color: Colors.white70,
                        ),
                        onTap: () {
                          if (!avail) {
                            _openDetail(em['id'] as int, em);
                            return;
                          }
                          Navigator.pop(ctx);
                          final seasonEps = (s['episodes'] as List<dynamic>)
                              .map((x) => Map<String, dynamic>.from(x as Map))
                              .where((x) => x['available'] != false)
                              .toList();
                          _openPlayer(em, episodes: seasonEps);
                        },
                      ),
                    );
                  },
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final hero = _continueWatching.isNotEmpty
        ? _continueWatching.first
        : (_items.isNotEmpty ? _items.first : null);

    // Group items by folder_category
    final Map<String, List<Map<String, dynamic>>> shelves = {};
    for (final item in _items) {
      final cat = (item['folder_category'] as String?) ?? 'Root';
      shelves.putIfAbsent(cat, () => []).add(item);
    }

    return Container(
      color: const Color(0xFF0A0A0A),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1180),
          child: RefreshIndicator(
            onRefresh: _loadVideos,
            child: ListView(
              controller: _scrollCtrl,
              padding: const EdgeInsets.only(bottom: 28),
              children: [
                if (hero != null) _buildHeroBanner(hero),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
                  child: Row(
                    children: [
                      if (widget.onBack != null) ...[
                        IconButton(
                          icon: const Icon(
                            Icons.arrow_back,
                            color: Colors.white,
                          ),
                          onPressed: widget.onBack,
                        ),
                        const SizedBox(width: 4),
                      ],
                      Expanded(
                        child: TextField(
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 14,
                          ),
                          decoration: InputDecoration(
                            hintText: 'Search movies, anime, shows...',
                            hintStyle: const TextStyle(color: Colors.white54),
                            prefixIcon: const Icon(
                              Icons.search,
                              color: Colors.white54,
                              size: 20,
                            ),
                            filled: true,
                            fillColor: const Color(0xFF141414),
                            contentPadding: const EdgeInsets.symmetric(
                              vertical: 0,
                            ),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(12),
                              borderSide: BorderSide.none,
                            ),
                          ),
                          onChanged: (v) {
                            _searchQuery = v;
                            _loadVideos();
                          },
                        ),
                      ),
                      if (!widget.api.isReadOnly) ...[
                        const SizedBox(width: 8),
                        IconButton(
                          tooltip: 'Add existing video from storage',
                          color: Colors.white,
                          icon: const Icon(
                            Icons.video_library_outlined,
                            size: 20,
                          ),
                          onPressed: _showExistingVideoPicker,
                        ),
                        const SizedBox(width: 6),
                        FilledButton.icon(
                          style: FilledButton.styleFrom(
                            backgroundColor: const Color(0xFFE50914),
                            foregroundColor: Colors.white,
                          ),
                          icon: const Icon(Icons.add, size: 16),
                          label: const Text('Add Video'),
                          onPressed: () async {
                            try {
                              final files = await FilePicker.pickFiles(
                                type: FileType.custom,
                                allowedExtensions: [
                                  'mp4',
                                  'mkv',
                                  'webm',
                                  'mov',
                                  'avi',
                                  'm4v',
                                ],
                              );
                              if (files.isEmpty) return;
                              if (widget.onAddVideos != null) {
                                widget.onAddVideos!(files);
                              } else {
                                final drive = widget.activeDrive ?? 'HDD_2';
                                await widget.api.uploadFiles(
                                  drive,
                                  'Media',
                                  files,
                                );
                                await widget.api.scanVideos();
                              }
                              Future.delayed(
                                const Duration(seconds: 2),
                                _loadVideos,
                              );
                            } catch (e) {
                              if (context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(
                                    content: Text('Video add failed: $e'),
                                  ),
                                );
                              }
                            }
                          },
                        ),
                      ],
                      const SizedBox(width: 6),
                      IconButton(
                        tooltip: 'Scan Videos',
                        style: IconButton.styleFrom(
                          backgroundColor: const Color(0xFF141414),
                        ),
                        icon: const Icon(Icons.refresh, color: Colors.white),
                        onPressed: () async {
                          await widget.api.scanVideos();
                          Future.delayed(
                            const Duration(seconds: 1),
                            _loadVideos,
                          );
                        },
                      ),
                    ],
                  ),
                ),
                if (!_ffmpegAvailable)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                    child: Text(
                      'FFmpeg not in PATH — direct streaming active (thumbnails/transcode pending)',
                      style: TextStyle(fontSize: 11, color: Colors.white54),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
                  child: Row(
                    children: [
                      ChoiceChip(
                        label: const Text('Movies / All'),
                        selected: _tabMode == 'all',
                        selectedColor: const Color(0xFFE50914),
                        backgroundColor: const Color(0xFF141414),
                        labelStyle: TextStyle(
                          color: _tabMode == 'all'
                              ? Colors.white
                              : Colors.white70,
                          fontWeight: FontWeight.w600,
                          fontSize: 12,
                        ),
                        onSelected: (_) => setState(() => _tabMode = 'all'),
                      ),
                      const SizedBox(width: 8),
                      ChoiceChip(
                        label: Text('Series (${_series.length})'),
                        selected: _tabMode == 'series',
                        selectedColor: const Color(0xFFE50914),
                        backgroundColor: const Color(0xFF141414),
                        labelStyle: TextStyle(
                          color: _tabMode == 'series'
                              ? Colors.white
                              : Colors.white70,
                          fontWeight: FontWeight.w600,
                          fontSize: 12,
                        ),
                        onSelected: (_) => setState(() => _tabMode = 'series'),
                      ),
                    ],
                  ),
                ),
                if (_tabMode == 'all' && _categories.isNotEmpty)
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 8,
                    ),
                    child: Row(
                      children: ['', ..._categories].map((cat) {
                        final selected = _selectedCategory == cat;
                        return Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: ChoiceChip(
                            label: Text(cat.isEmpty ? 'All' : cat),
                            selected: selected,
                            selectedColor: const Color(0xFFE50914),
                            backgroundColor: const Color(0xFF141414),
                            labelStyle: TextStyle(
                              color: selected ? Colors.white : Colors.white70,
                              fontWeight: FontWeight.w600,
                              fontSize: 12,
                            ),
                            onSelected: (_) {
                              setState(() => _selectedCategory = cat);
                              _loadVideos();
                            },
                          ),
                        );
                      }).toList(),
                    ),
                  ),
                if (_continueWatching.isNotEmpty) ...[
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 10, 16, 8),
                    child: Text(
                      'Continue Watching',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  SizedBox(
                    height: 150,
                    child: ListView.builder(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      itemCount: _continueWatching.length,
                      itemBuilder: (_, idx) {
                        final v = _continueWatching[idx];
                        final dur = (v['duration'] as num?)?.toDouble() ?? 0.0;
                        final pos =
                            (v['resume_position_seconds'] as num?)
                                ?.toDouble() ??
                            0.0;
                        final progress = dur > 0
                            ? (pos / dur).clamp(0.0, 1.0)
                            : 0.0;
                        return GestureDetector(
                          onTap: () => _openPlayer(v),
                          child: Container(
                            width: 190,
                            margin: const EdgeInsets.only(right: 10),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(10),
                                  child: SizedBox(
                                    width: 190,
                                    height: 106,
                                    child: Stack(
                                      fit: StackFit.expand,
                                      children: [
                                        AuthNetworkImage(
                                          url: widget.api.videoThumbnailUrl(
                                            v['id'] as int,
                                          ),
                                          api: widget.api,
                                          fit: BoxFit.cover,
                                          errorWidget: (_, _, _) => Container(
                                            color: const Color(0xFF141414),
                                          ),
                                        ),
                                        Positioned(
                                          left: 0,
                                          right: 0,
                                          bottom: 0,
                                          child: LinearProgressIndicator(
                                            value: progress,
                                            minHeight: 3,
                                            backgroundColor: Colors.white24,
                                            valueColor:
                                                const AlwaysStoppedAnimation(
                                                  Color(0xFFE50914),
                                                ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  v['title'] as String? ?? '',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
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
                if (_tabMode == 'series') ...[
                  if (_series.isEmpty)
                    const Padding(
                      padding: EdgeInsets.all(40),
                      child: Center(
                        child: Text(
                          'No series detected.\nName episodes like Show.S01E01.mkv or place them in Show/Season 1/.',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.white54),
                        ),
                      ),
                    )
                  else
                    ..._series.map((sr) {
                      final posterId = sr['poster_video_id'] as int?;
                      final availCount = (sr['available_count'] as int?) ?? 0;
                      final totalCount = (sr['episode_count'] as int?) ?? 0;
                      return ListTile(
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 6,
                        ),
                        leading: ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: posterId != null
                              ? AuthNetworkImage(
                                  url: widget.api.videoThumbnailUrl(posterId),
                                  api: widget.api,
                                  width: 96,
                                  height: 54,
                                  fit: BoxFit.cover,
                                  errorWidget: (_, _, _) => Container(
                                    width: 96,
                                    height: 54,
                                    color: const Color(0xFF141414),
                                  ),
                                )
                              : Container(
                                  width: 96,
                                  height: 54,
                                  color: const Color(0xFF141414),
                                ),
                        ),
                        title: Text(
                          sr['series_name'] as String? ?? 'Series',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        subtitle: Text(
                          '${sr['season_count']} seasons • $totalCount episodes${availCount < totalCount ? " • ${totalCount - availCount} offline" : ""}',
                          style: const TextStyle(
                            color: Colors.white60,
                            fontSize: 12,
                          ),
                        ),
                        trailing: const Icon(
                          Icons.chevron_right,
                          color: Colors.white54,
                        ),
                        onTap: () => _openSeriesPicker(sr),
                      );
                    }),
                ] else if (_loading)
                  const SizedBox(height: 360, child: VideoShelvesSkeleton())
                else if (shelves.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(40),
                    child: Center(
                      child: Text(
                        'No videos found. Tap refresh to scan.',
                        style: TextStyle(color: Colors.white54),
                      ),
                    ),
                  )
                else
                  ...shelves.entries.map((entry) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
                          child: Text(
                            entry.key,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        SizedBox(
                          height: 158,
                          child: ListView.builder(
                            scrollDirection: Axis.horizontal,
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            itemCount: entry.value.length,
                            itemBuilder: (_, idx) {
                              final v = entry.value[idx];
                              final avail = v['available'] != false;
                              final durStr = _fmtDuration(
                                v['duration'] as num?,
                              );
                              final resStr = (v['resolution'] as String?) ?? '';
                              return GestureDetector(
                                onTap: () => _openDetail(v['id'] as int, v),
                                child: Opacity(
                                  opacity: avail ? 1.0 : 0.55,
                                  child: Container(
                                    width: 170,
                                    margin: const EdgeInsets.only(right: 10),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        ClipRRect(
                                          borderRadius: BorderRadius.circular(
                                            10,
                                          ),
                                          child: SizedBox(
                                            width: 170,
                                            height: 98,
                                            child: Stack(
                                              fit: StackFit.expand,
                                              children: [
                                                AuthNetworkImage(
                                                  url: widget.api
                                                      .videoThumbnailUrl(
                                                        v['id'] as int,
                                                      ),
                                                  api: widget.api,
                                                  fit: BoxFit.cover,
                                                  errorWidget: (_, _, _) =>
                                                      Container(
                                                        color: const Color(
                                                          0xFF141414,
                                                        ),
                                                      ),
                                                ),
                                                if (!avail)
                                                  Positioned(
                                                    top: 6,
                                                    right: 6,
                                                    child: Container(
                                                      padding:
                                                          const EdgeInsets.symmetric(
                                                            horizontal: 6,
                                                            vertical: 2,
                                                          ),
                                                      decoration: BoxDecoration(
                                                        color: Colors
                                                            .orange
                                                            .shade900
                                                            .withValues(
                                                              alpha: 0.9,
                                                            ),
                                                        borderRadius:
                                                            BorderRadius.circular(
                                                              6,
                                                            ),
                                                      ),
                                                      child: const Text(
                                                        'Offline',
                                                        style: TextStyle(
                                                          color: Colors.white,
                                                          fontSize: 10,
                                                          fontWeight:
                                                              FontWeight.w700,
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                if (resStr.isNotEmpty)
                                                  Positioned(
                                                    top: 6,
                                                    left: 6,
                                                    child: _badge(resStr),
                                                  ),
                                                if (durStr.isNotEmpty)
                                                  Positioned(
                                                    bottom: 6,
                                                    right: 6,
                                                    child: _badge(durStr),
                                                  ),
                                              ],
                                            ),
                                          ),
                                        ),
                                        const SizedBox(height: 6),
                                        Text(
                                          v['title'] as String? ?? '',
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 12,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                      ],
                    );
                  }),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _badge(String text) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: Colors.black87,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        text,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 10,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  Widget _buildHeroBanner(Map<String, dynamic> hero) {
    final pos = (hero['resume_position_seconds'] as num?)?.toDouble() ?? 0.0;
    final durStr = _fmtDuration(hero['duration'] as num?);
    final resStr = (hero['resolution'] as String?) ?? '';
    return SizedBox(
      height: 250,
      child: Stack(
        fit: StackFit.expand,
        children: [
          AuthNetworkImage(
            url: widget.api.videoThumbnailUrl(hero['id'] as int),
            api: widget.api,
            fit: BoxFit.cover,
            errorWidget: (_, _, _) => Container(color: const Color(0xFF141414)),
          ),
          Container(
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Colors.transparent,
                  Color(0xCC0A0A0A),
                  Color(0xFF0A0A0A),
                ],
              ),
            ),
          ),
          Positioned(
            left: 16,
            right: 16,
            bottom: 14,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  hero['title'] as String? ?? '',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 22,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    if (resStr.isNotEmpty) ...[
                      _badge(resStr),
                      const SizedBox(width: 6),
                    ],
                    if (durStr.isNotEmpty) ...[
                      _badge(durStr),
                      const SizedBox(width: 6),
                    ],
                    _badge((hero['folder_category'] as String?) ?? 'Video'),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: Colors.white,
                          foregroundColor: Colors.black,
                        ),
                        onPressed: () => _openPlayer(hero),
                        icon: const Icon(Icons.play_arrow),
                        label: Text(
                          pos > 5 ? 'Resume ${_fmtDuration(pos)}' : 'Play',
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton.tonalIcon(
                        style: FilledButton.styleFrom(
                          backgroundColor: Colors.white12,
                          foregroundColor: Colors.white,
                        ),
                        onPressed: () => _openDetail(hero['id'] as int),
                        icon: const Icon(Icons.info_outline),
                        label: const Text('Info'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class VideoDetailScreen extends StatefulWidget {
  final CloudApiClient api;
  final int videoId;

  const VideoDetailScreen({
    super.key,
    required this.api,
    required this.videoId,
  });

  @override
  State<VideoDetailScreen> createState() => _VideoDetailScreenState();
}

class _VideoDetailScreenState extends State<VideoDetailScreen> {
  Map<String, dynamic>? _video;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final d = await widget.api.getVideoDetail(widget.videoId);
      if (mounted) {
        setState(() {
          _video = d;
          _loading = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  String _fmtDuration(num? sec) {
    if (sec == null || sec <= 0) return '—';
    final total = sec.round();
    final m = total ~/ 60;
    final s = total % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final v = _video;
    final episodes = (v?['episodes'] as List<dynamic>? ?? [])
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();

    return Scaffold(
      backgroundColor: const Color(0xFF0A0A0A),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        foregroundColor: Colors.white,
      ),
      body: _loading || v == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.only(bottom: 24),
              children: [
                AspectRatio(
                  aspectRatio: 16 / 9,
                  child: AuthNetworkImage(
                    url: widget.api.videoThumbnailUrl(v['id'] as int),
                    api: widget.api,
                    fit: BoxFit.cover,
                    errorWidget: (_, _, _) =>
                        Container(color: const Color(0xFF141414)),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        v['title'] as String? ?? '',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 22,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '${v['folder_category']} • ${_fmtDuration(v['duration'] as num?)} • ${v['resolution'] ?? ''} • ${v['codec'] ?? ''} • Watches: ${v['watch_count'] ?? 0}',
                        style: const TextStyle(
                          color: Colors.white60,
                          fontSize: 12,
                        ),
                      ),
                      const SizedBox(height: 14),
                      SizedBox(
                        width: double.infinity,
                        height: 46,
                        child: FilledButton.icon(
                          style: FilledButton.styleFrom(
                            backgroundColor: const Color(0xFFE50914),
                            foregroundColor: Colors.white,
                          ),
                          icon: const Icon(Icons.play_arrow),
                          label: Text(
                            ((v['resume_position_seconds'] as num?) ?? 0) > 5
                                ? 'Resume from ${_fmtDuration(v['resume_position_seconds'] as num?)}'
                                : 'Play',
                          ),
                          onPressed: () {
                            Navigator.of(context).push(
                              MaterialPageRoute(
                                fullscreenDialog: true,
                                builder: (_) => VideoPlayerScreen(
                                  api: widget.api,
                                  video: v,
                                  episodes: episodes,
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                      if (episodes.isNotEmpty) ...[
                        const SizedBox(height: 20),
                        const Text(
                          'Episodes / More in Folder',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 8),
                        ...episodes.map((ep) {
                          final isCurrent = ep['id'] == v['id'];
                          return ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: ClipRRect(
                              borderRadius: BorderRadius.circular(8),
                              child: AuthNetworkImage(
                                url: widget.api.videoThumbnailUrl(
                                  ep['id'] as int,
                                ),
                                api: widget.api,
                                width: 88,
                                height: 50,
                                fit: BoxFit.cover,
                                errorWidget: (_, _, _) =>
                                    Container(color: const Color(0xFF141414)),
                              ),
                            ),
                            title: Text(
                              ep['title'] as String? ?? '',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: isCurrent
                                    ? const Color(0xFFE50914)
                                    : Colors.white,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            subtitle: Text(
                              _fmtDuration(ep['duration'] as num?),
                              style: const TextStyle(
                                color: Colors.white54,
                                fontSize: 12,
                              ),
                            ),
                            onTap: () {
                              Navigator.of(context).push(
                                MaterialPageRoute(
                                  fullscreenDialog: true,
                                  builder: (_) => VideoPlayerScreen(
                                    api: widget.api,
                                    video: ep,
                                    episodes: episodes,
                                  ),
                                ),
                              );
                            },
                          );
                        }),
                      ],
                    ],
                  ),
                ),
              ],
            ),
    );
  }
}

class VideoPlayerScreen extends StatefulWidget {
  final CloudApiClient api;
  final Map<String, dynamic> video;
  final List<Map<String, dynamic>> episodes;

  const VideoPlayerScreen({
    super.key,
    required this.api,
    required this.video,
    this.episodes = const [],
  });

  @override
  State<VideoPlayerScreen> createState() => _VideoPlayerScreenState();
}

class _VideoPlayerScreenState extends State<VideoPlayerScreen>
    with WidgetsBindingObserver {
  static const MethodChannel _videoChannel = MethodChannel(
    'com.nodecloud/video',
  );
  static const String _subPrefsKey = 'nodecloud_subtitle_prefs_v1';

  late final Player _player;
  late final VideoController _controller;
  late Map<String, dynamic> _currentVideo;

  bool _showControls = true;
  String _quality = 'original'; // original | auto | 1080p | 720p | 480p
  List<String> _availableQualities = const [
    'original',
    'auto',
    '1080p',
    '720p',
    '480p',
  ];
  String _transcodeSessionId = '';
  bool _isLandscape = false;
  BoxFit _fit = BoxFit.contain;
  double _speed = 1.0;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  double _lastValidPositionSec = 0.0;
  double _pendingSeekSec = 0.0;
  bool _playing = false;
  bool _intendedPlaying = true;
  bool _didAutoResume = false;
  bool _isDisposed = false;

  // PiP & Gesture HUD
  bool _inPip = false;
  bool _pipSupported = false;
  double _brightness = 0.5;
  double _volume = 100.0;
  String? _gestureHudText;
  IconData? _gestureHudIcon;
  Timer? _gestureHudTimer;
  int _doubleTapAccumSec = 0;
  bool _doubleTapForward = true;
  Timer? _doubleTapResetTimer;

  // Subtitles
  List<Map<String, dynamic>> _subTracks = [];
  String? _selectedSubId;
  double _subDelaySec = 0.0;
  String _subSizePreset = 'medium';
  double _subBottomMargin = 24.0;

  // Seek-bar preview sprite
  bool _scrubbing = false;
  double _scrubSec = 0.0;
  Map<String, dynamic>? _spriteMeta;
  ui.Image? _spriteImage;

  int _retryAttempt = 0;
  bool _retrying = false;
  bool _fatalFailed = false;
  String? _statusMessage;
  Timer? _hideTimer;
  Timer? _progressTimer;
  Timer? _bufferWatchdog;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _currentVideo = Map<String, dynamic>.from(widget.video);
    _lastValidPositionSec =
        (_currentVideo['resume_position_seconds'] as num?)?.toDouble() ?? 0.0;
    _player = Player();
    _controller = VideoController(_player);

    unawaited(_loadSubPrefs());
    if (!kIsWeb) {
      _videoChannel.setMethodCallHandler((call) async {
        if (call.method == 'onPipChanged' && mounted) {
          setState(() => _inPip = call.arguments == true);
        }
      });
      unawaited(
        _videoChannel
            .invokeMethod<bool>('isPipSupported')
            .then((ok) {
              if (mounted) setState(() => _pipSupported = ok == true);
            })
            .catchError((_) {}),
      );
    }

    _player.stream.position.listen((p) {
      if (_isDisposed) return;
      if (p.inSeconds > 0) {
        _lastValidPositionSec = p.inSeconds.toDouble();
      }
      if (mounted) setState(() => _position = p);
    });
    _player.stream.duration.listen((d) {
      if (_isDisposed) return;
      if (mounted) setState(() => _duration = d);
      if (!_didAutoResume && d.inSeconds > 0) {
        _didAutoResume = true;
        if (_pendingSeekSec > 1) {
          final target = _pendingSeekSec;
          _pendingSeekSec = 0.0;
          _player.seek(Duration(seconds: target.round()));
        } else {
          final resume =
              (_currentVideo['resume_position_seconds'] as num?)?.toDouble() ??
              0.0;
          final completed = (_currentVideo['is_completed'] as int?) ?? 0;
          if (resume > 5 && completed == 0) {
            _player.seek(Duration(seconds: resume.round()));
          }
        }
      }
    });
    _player.stream.playing.listen((pl) {
      if (_isDisposed) return;
      if (mounted) {
        setState(() {
          _playing = pl;
          if (pl) {
            _retryAttempt = 0;
            _retrying = false;
            _fatalFailed = false;
            _statusMessage = null;
          }
        });
      }
      if (!pl) _saveProgress();
    });
    _player.stream.buffering.listen((buf) {
      if (_isDisposed) return;
      _bufferWatchdog?.cancel();
      if (buf && _intendedPlaying && !_retrying && !_fatalFailed) {
        _bufferWatchdog = Timer(const Duration(seconds: 15), () {
          if (!_isDisposed && _intendedPlaying && !_retrying) {
            _scheduleRetry('Buffering stalled');
          }
        });
      }
    });
    _player.stream.error.listen((err) {
      if (_isDisposed || err.isEmpty) return;
      if (!_retrying && !_fatalFailed) {
        _scheduleRetry(err);
      }
    });

    _openStream(initialCheck: true);
    _progressTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (_playing) _saveProgress();
    });
    _resetHideTimer();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached) {
      _saveProgress();
    }
  }

  Future<void> _stopCurrentTranscode() async {
    final sid = _transcodeSessionId;
    _transcodeSessionId = '';
    if (sid.isNotEmpty) {
      await widget.api.stopVideoTranscode(sid);
    }
  }

  Future<void> _openStream({
    bool initialCheck = false,
    double? preserveSeekSec,
  }) async {
    _didAutoResume = false;
    _bufferWatchdog?.cancel();
    if (preserveSeekSec != null && preserveSeekSec > 0) {
      _pendingSeekSec = preserveSeekSec;
    }

    final customUrl = _currentVideo['stream_url'] as String?;
    final id = (_currentVideo['id'] as int?) ?? 0;

    if (initialCheck && customUrl == null && id > 0) {
      try {
        final info = await widget.api.getVideoPlaybackInfo(
          id,
          client: kIsWeb ? 'web' : 'mobile',
        );
        if (!mounted || _isDisposed) return;
        if (info['available'] == false) {
          setState(() {
            _fatalFailed = true;
            _intendedPlaying = false;
            _statusMessage = (info['reason'] as String?) ?? 'Video unavailable';
          });
          return;
        }
        final quals =
            (info['available_qualities'] as List<dynamic>?)
                ?.map((e) => e.toString())
                .toList() ??
            ['original'];
        setState(() {
          _availableQualities = quals;
          if (info['transcode_recommended'] == true && _quality == 'original') {
            _quality = quals.contains('auto')
                ? 'auto'
                : (quals.contains('720p') ? '720p' : 'original');
          }
        });
      } catch (_) {}
    }

    await _stopCurrentTranscode();
    String rawUrl;
    if (customUrl != null) {
      rawUrl = customUrl;
    } else if (_quality != 'original' && id > 0) {
      try {
        final startSec = preserveSeekSec ?? 0.0;
        final res = await widget.api.startVideoTranscode(
          id,
          quality: _quality,
          startSec: startSec,
        );
        _transcodeSessionId = (res['session_id'] as String?) ?? '';
        final plPath = kIsWeb
            ? ((res['signed_playlist_url'] as String?) ??
                  (res['playlist_url'] as String))
            : (res['playlist_url'] as String);
        rawUrl = widget.api.absoluteUrl(plPath);
        if (startSec > 0) {
          _pendingSeekSec = 0.0; // FFmpeg already sought via -ss
        }
      } catch (e) {
        if (mounted) {
          setState(() => _statusMessage = 'Transcode fallback: $e');
        }
        _quality = 'original';
        rawUrl = widget.api.videoStreamUrl(id);
      }
    } else {
      rawUrl = widget.api.videoStreamUrl(id);
    }

    try {
      final url = await widget.api.resolvePlayableStreamUrl(rawUrl);
      if (_isDisposed || !mounted) return;
      await _player.open(
        Media(
          url,
          httpHeaders: url.startsWith('http://127.0.0.1:')
              ? const {}
              : widget.api.authHeaders,
        ),
      );
      if (customUrl == null && id > 0) {
        unawaited(_loadSubTracksAndApply(id));
        unawaited(_loadPreviewSprite(id));
      }
    } catch (e) {
      if (!_isDisposed && mounted) {
        _scheduleRetry(e.toString());
      }
    }
  }

  Future<void> _loadSubPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_subPrefsKey);
      if (raw == null || raw.isEmpty) return;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      if (!mounted) return;
      setState(() {
        _subSizePreset = (map['size'] as String?) ?? 'medium';
        _subBottomMargin = ((map['margin'] as num?) ?? 24.0).toDouble();
      });
    } catch (_) {}
  }

  Future<void> _saveSubPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _subPrefsKey,
        jsonEncode({'size': _subSizePreset, 'margin': _subBottomMargin}),
      );
    } catch (_) {}
  }

  double _subFontSize() {
    switch (_subSizePreset) {
      case 'small':
        return 14.0;
      case 'large':
        return 22.0;
      case 'xlarge':
        return 26.0;
      default:
        return 18.0;
    }
  }

  Future<void> _loadSubTracksAndApply(int id) async {
    try {
      final list = await widget.api.getVideoSubtitles(id);
      if (!mounted || _isDisposed) return;
      final tracks = list
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      setState(() {
        _subTracks = tracks;
        if (_selectedSubId == null && tracks.isNotEmpty) {
          _selectedSubId = tracks.first['id'] as String?;
        }
      });
      await _applySubtitleTrack(_selectedSubId);
    } catch (_) {}
  }

  Future<void> _applySubtitleTrack(String? trackId) async {
    final id = (_currentVideo['id'] as int?) ?? 0;
    if (trackId == null || id <= 0) {
      await _player.setSubtitleTrack(SubtitleTrack.no());
      return;
    }
    try {
      final rawSubUrl = await widget.api.signMediaUrl(
        '/api/videos/$id/subtitle',
        query: {'track': trackId},
      );
      final subUrl = await widget.api.resolvePlayableStreamUrl(rawSubUrl);
      await _player.setSubtitleTrack(SubtitleTrack.uri(subUrl));
    } catch (_) {}
  }

  Future<void> _applySubDelay(double sec) async {
    try {
      await (_player.platform as dynamic)?.setProperty(
        'sub-delay',
        sec.toStringAsFixed(2),
      );
    } catch (_) {}
  }

  Future<void> _loadPreviewSprite(int id) async {
    try {
      final meta = await widget.api.getVideoPreviewMeta(id);
      if (!mounted || _isDisposed) return;
      setState(() => _spriteMeta = meta);
      if (meta['status'] == 'ready') {
        final f = await widget.api.pinnedCacheManager.getSingleFile(
          widget.api.videoPreviewSpriteUrl(id),
          headers: widget.api.authHeaders,
        );
        final bytes = await f.readAsBytes();
        ui.decodeImageFromList(bytes, (img) {
          if (mounted && !_isDisposed) {
            setState(() => _spriteImage = img);
          } else {
            img.dispose();
          }
        });
      }
    } catch (_) {}
  }

  void _showGestureHud(IconData icon, String text) {
    _gestureHudTimer?.cancel();
    setState(() {
      _gestureHudIcon = icon;
      _gestureHudText = text;
    });
    _gestureHudTimer = Timer(const Duration(milliseconds: 900), () {
      if (mounted) setState(() => _gestureHudText = null);
    });
  }

  Future<void> _enterPip() async {
    if (kIsWeb || !_pipSupported) return;
    try {
      await _videoChannel.invokeMethod('enterPip', {
        'aspectWidth': 16,
        'aspectHeight': 9,
      });
    } catch (_) {}
  }

  void _scheduleRetry(String reason) {
    if (_isDisposed || _retrying) return;
    if (_retryAttempt >= 3) {
      if (mounted) {
        setState(() {
          _retrying = false;
          _fatalFailed = true;
          _statusMessage = 'Stream interrupted ($reason)';
        });
      }
      return;
    }
    _retryAttempt++;
    final delay = _retryAttempt == 1
        ? const Duration(milliseconds: 350)
        : Duration(seconds: 1 << (_retryAttempt - 1)); // 350ms, 2s, 4s
    final resumeAt = _position.inSeconds > 0
        ? _position.inSeconds.toDouble()
        : _lastValidPositionSec;
    if (resumeAt > 0) {
      _lastValidPositionSec = resumeAt;
    }
    if (mounted) {
      setState(() {
        _retrying = true;
        _statusMessage =
            'Reconnecting from ${_fmt(Duration(seconds: resumeAt.round()))} ($_retryAttempt/3)...';
      });
    }
    Future.delayed(delay, () async {
      if (_isDisposed || !mounted) return;
      try {
        await widget.api.endpointManager.refreshRoute(force: true);
      } catch (_) {}
      if (_isDisposed || !mounted) return;
      _retrying = false;
      await _openStream(preserveSeekSec: resumeAt);
    });
  }

  Future<void> _saveProgress() async {
    final id = (_currentVideo['id'] as int?) ?? 0;
    if (id <= 0) return;
    final posSec = _position.inSeconds > 0
        ? _position.inSeconds.toDouble()
        : _lastValidPositionSec;
    if (posSec <= 0) return;
    await widget.api.saveVideoProgress(
      id,
      posSec,
      durationSeconds: _duration.inSeconds.toDouble(),
    );
  }

  void _resetHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && _playing) setState(() => _showControls = false);
    });
  }

  Map<String, dynamic>? get _nextEpisode {
    if (widget.episodes.isEmpty) return null;
    final idx = widget.episodes.indexWhere(
      (e) => e['id'] == _currentVideo['id'],
    );
    if (idx >= 0 && idx + 1 < widget.episodes.length) {
      return widget.episodes[idx + 1];
    }
    return null;
  }

  @override
  void dispose() {
    _isDisposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _hideTimer?.cancel();
    _progressTimer?.cancel();
    _bufferWatchdog?.cancel();
    _gestureHudTimer?.cancel();
    _doubleTapResetTimer?.cancel();
    _spriteImage?.dispose();
    if (!kIsWeb) {
      _videoChannel.setMethodCallHandler(null);
      unawaited(
        _videoChannel.invokeMethod('resetBrightness').catchError((_) {}),
      );
    }
    unawaited(_saveProgress());
    unawaited(_stopCurrentTranscode());
    _player.dispose();
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  String _fmt(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  String _qualityLabel(String q) {
    if (q == 'original') return 'Original';
    if (q == 'auto') return 'Auto (HLS)';
    return q.toUpperCase();
  }

  @override
  Widget build(BuildContext context) {
    final maxSec = _duration.inSeconds > 0
        ? _duration.inSeconds.toDouble()
        : 1.0;
    final curSec = _position.inSeconds.toDouble().clamp(0.0, maxSec);
    final showNextEp =
        _nextEpisode != null &&
        _duration.inSeconds > 0 &&
        _position.inSeconds >= _duration.inSeconds * 0.9;

    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        onTap: () {
          if (_inPip) return;
          setState(() => _showControls = !_showControls);
          if (_showControls) _resetHideTimer();
        },
        onDoubleTapDown: (details) {
          if (_inPip) return;
          final w = MediaQuery.of(context).size.width;
          final isLeft = details.localPosition.dx < w / 3;
          final isRight = details.localPosition.dx > w * 2 / 3;
          if (!isLeft && !isRight) return;
          final delta = isLeft ? -10 : 10;
          final target = Duration(
            seconds: (_position.inSeconds + delta).clamp(
              0,
              _duration.inSeconds,
            ),
          );
          _player.seek(target);
          _lastValidPositionSec = target.inSeconds.toDouble();
          _saveProgress();

          _doubleTapResetTimer?.cancel();
          setState(() {
            if (_doubleTapForward == isRight) {
              _doubleTapAccumSec += delta;
            } else {
              _doubleTapForward = isRight;
              _doubleTapAccumSec = delta;
            }
          });
          _doubleTapResetTimer = Timer(const Duration(milliseconds: 800), () {
            if (mounted) setState(() => _doubleTapAccumSec = 0);
          });
        },
        onVerticalDragUpdate: (details) {
          if (_inPip) return;
          final w = MediaQuery.of(context).size.width;
          final delta = -details.delta.dy / 220.0;
          if (details.localPosition.dx < w / 2) {
            if (kIsWeb) return;
            _brightness = (_brightness + delta).clamp(0.05, 1.0);
            unawaited(
              _videoChannel
                  .invokeMethod('setBrightness', {'value': _brightness})
                  .catchError((_) {}),
            );
            _showGestureHud(
              Icons.brightness_6,
              '${(_brightness * 100).round()}%',
            );
          } else {
            _volume = (_volume + delta * 100.0).clamp(0.0, 100.0);
            unawaited(_player.setVolume(_volume));
            _showGestureHud(
              _volume == 0 ? Icons.volume_off : Icons.volume_up,
              '${_volume.round()}%',
            );
          }
        },
        child: Stack(
          fit: StackFit.expand,
          children: [
            Center(
              child: Video(
                controller: _controller,
                fit: _fit,
                controls: NoVideoControls,
                subtitleViewConfiguration: SubtitleViewConfiguration(
                  style: TextStyle(
                    fontSize: _subFontSize(),
                    color: Colors.white,
                    backgroundColor: Colors.black54,
                  ),
                  padding: EdgeInsets.fromLTRB(16, 0, 16, _subBottomMargin),
                ),
              ),
            ),
            if (!_inPip && _gestureHudText != null)
              Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black87,
                    borderRadius: BorderRadius.circular(24),
                    border: Border.all(color: Colors.white24),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _gestureHudIcon ?? Icons.tune,
                        color: Colors.white,
                        size: 20,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        _gestureHudText!,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            if (!_inPip && _doubleTapAccumSec != 0)
              Align(
                alignment: _doubleTapForward
                    ? Alignment.centerRight
                    : Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 36),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black87,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      '${_doubleTapAccumSec > 0 ? '+' : ''}${_doubleTapAccumSec}s',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ),
              ),
            if (!_inPip && _retrying && _statusMessage != null)
              Positioned(
                top: 56,
                left: 0,
                right: 0,
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black87,
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: Colors.white24),
                    ),
                    child: Text(
                      _statusMessage!,
                      style: const TextStyle(color: Colors.white, fontSize: 12),
                    ),
                  ),
                ),
              ),
            if (_fatalFailed)
              Container(
                color: Colors.black87,
                padding: const EdgeInsets.all(24),
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.error_outline,
                        color: Colors.redAccent,
                        size: 42,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        _statusMessage ?? 'Playback failed',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 14,
                        ),
                      ),
                      const SizedBox(height: 16),
                      Wrap(
                        spacing: 10,
                        children: [
                          FilledButton(
                            onPressed: () {
                              setState(() {
                                _fatalFailed = false;
                                _retryAttempt = 0;
                                _intendedPlaying = true;
                              });
                              _openStream(
                                preserveSeekSec: _lastValidPositionSec,
                              );
                            },
                            child: const Text('Retry'),
                          ),
                          if (_quality != '720p')
                            OutlinedButton(
                              onPressed: () {
                                setState(() {
                                  _fatalFailed = false;
                                  _retryAttempt = 0;
                                  _intendedPlaying = true;
                                  _quality = '720p';
                                });
                                _openStream(
                                  preserveSeekSec: _lastValidPositionSec,
                                );
                              },
                              child: const Text('Switch to 720p'),
                            ),
                          TextButton(
                            onPressed: () => Navigator.pop(context),
                            child: const Text('Back'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            if (!_inPip && _showControls && !_fatalFailed)
              Container(
                color: Colors.black54,
                padding: const EdgeInsets.symmetric(
                  horizontal: 18,
                  vertical: 12,
                ),
                child: SafeArea(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Row(
                        children: [
                          IconButton(
                            icon: const Icon(
                              Icons.arrow_back,
                              color: Colors.white,
                            ),
                            onPressed: () => Navigator.pop(context),
                          ),
                          Expanded(
                            child: Text(
                              _currentVideo['title'] as String? ?? '',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: 'Subtitles & Timing',
                            icon: Icon(
                              Icons.subtitles,
                              color: _selectedSubId != null
                                  ? const Color(0xFFE50914)
                                  : Colors.white70,
                            ),
                            onPressed: () {
                              showModalBottomSheet(
                                context: context,
                                backgroundColor: const Color(0xFF141418),
                                isScrollControlled: true,
                                shape: const RoundedRectangleBorder(
                                  borderRadius: BorderRadius.vertical(
                                    top: Radius.circular(22),
                                  ),
                                ),
                                builder: (_) => SubtitleCustomizationSheet(
                                  tracks: _subTracks,
                                  selectedTrackId: _selectedSubId,
                                  delaySeconds: _subDelaySec,
                                  sizePreset: _subSizePreset,
                                  bottomMargin: _subBottomMargin,
                                  onSelectTrack: (tid) {
                                    setState(() => _selectedSubId = tid);
                                    _applySubtitleTrack(tid);
                                  },
                                  onChangeDelay: (d) {
                                    setState(() => _subDelaySec = d);
                                    _applySubDelay(d);
                                  },
                                  onChangeSizePreset: (p) {
                                    setState(() => _subSizePreset = p);
                                    _saveSubPrefs();
                                  },
                                  onChangeBottomMargin: (m) {
                                    setState(() => _subBottomMargin = m);
                                    _saveSubPrefs();
                                  },
                                ),
                              );
                            },
                          ),
                          IconButton(
                            tooltip: 'Cast to TV',
                            icon: const Icon(
                              Icons.cast_rounded,
                              color: Colors.white,
                            ),
                            onPressed: () {
                              final vid = (_currentVideo['id'] as int?) ?? 0;
                              if (vid <= 0) return;
                              showModalBottomSheet(
                                context: context,
                                backgroundColor: const Color(0xFF141418),
                                isScrollControlled: true,
                                shape: const RoundedRectangleBorder(
                                  borderRadius: BorderRadius.vertical(
                                    top: Radius.circular(22),
                                  ),
                                ),
                                builder: (_) => CastToTvSheet(
                                  api: widget.api,
                                  videoId: vid,
                                  title:
                                      _currentVideo['title'] as String? ??
                                      'Video',
                                  videoChannel: _videoChannel,
                                ),
                              );
                            },
                          ),
                          if (!kIsWeb && _pipSupported)
                            IconButton(
                              tooltip: 'Picture-in-Picture',
                              icon: const Icon(
                                Icons.picture_in_picture_alt,
                                color: Colors.white,
                              ),
                              onPressed: _enterPip,
                            ),
                          IconButton(
                            icon: Icon(
                              _fit == BoxFit.contain
                                  ? Icons.fit_screen
                                  : Icons.aspect_ratio,
                              color: Colors.white,
                            ),
                            onPressed: () => setState(
                              () => _fit = _fit == BoxFit.contain
                                  ? BoxFit.cover
                                  : BoxFit.contain,
                            ),
                          ),
                          IconButton(
                            tooltip: 'Rotate Horizontal',
                            icon: Icon(
                              _isLandscape
                                  ? Icons.screen_lock_portrait
                                  : Icons.screen_rotation,
                              color: Colors.white,
                            ),
                            onPressed: () {
                              setState(() => _isLandscape = !_isLandscape);
                              if (_isLandscape) {
                                SystemChrome.setPreferredOrientations([
                                  DeviceOrientation.landscapeLeft,
                                  DeviceOrientation.landscapeRight,
                                ]);
                                SystemChrome.setEnabledSystemUIMode(
                                  SystemUiMode.immersiveSticky,
                                );
                              } else {
                                SystemChrome.setPreferredOrientations([
                                  DeviceOrientation.portraitUp,
                                ]);
                                SystemChrome.setEnabledSystemUIMode(
                                  SystemUiMode.edgeToEdge,
                                );
                              }
                            },
                          ),
                          TextButton(
                            onPressed: () {
                              const speeds = [0.75, 1.0, 1.25, 1.5, 2.0];
                              final next =
                                  speeds[(speeds.indexOf(_speed) + 1) %
                                      speeds.length];
                              setState(() => _speed = next);
                              _player.setRate(next);
                            },
                            child: Text(
                              '${_speed}x',
                              style: const TextStyle(color: Colors.white),
                            ),
                          ),
                          PopupMenuButton<String>(
                            onSelected: (q) {
                              if (q == _quality) return;
                              final curPos = _lastValidPositionSec;
                              setState(() => _quality = q);
                              _openStream(preserveSeekSec: curPos);
                            },
                            itemBuilder: (_) => _availableQualities
                                .map(
                                  (q) => PopupMenuItem(
                                    value: q,
                                    child: Row(
                                      children: [
                                        if (q == _quality)
                                          const Icon(Icons.check, size: 16),
                                        if (q == _quality)
                                          const SizedBox(width: 6),
                                        Text(_qualityLabel(q)),
                                      ],
                                    ),
                                  ),
                                )
                                .toList(),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 4,
                              ),
                              child: Text(
                                _qualityLabel(_quality),
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          IconButton(
                            icon: const Icon(
                              Icons.replay_10,
                              color: Colors.white,
                              size: 36,
                            ),
                            onPressed: () {
                              final t = Duration(
                                seconds: (_position.inSeconds - 10).clamp(
                                  0,
                                  _duration.inSeconds,
                                ),
                              );
                              _player.seek(t);
                              _lastValidPositionSec = t.inSeconds.toDouble();
                              _saveProgress();
                            },
                          ),
                          const SizedBox(width: 24),
                          IconButton(
                            icon: Icon(
                              _playing
                                  ? Icons.pause_circle_filled
                                  : Icons.play_circle_filled,
                              color: Colors.white,
                              size: 62,
                            ),
                            onPressed: () {
                              _intendedPlaying = !_playing;
                              _player.playOrPause();
                            },
                          ),
                          const SizedBox(width: 24),
                          IconButton(
                            icon: const Icon(
                              Icons.forward_10,
                              color: Colors.white,
                              size: 36,
                            ),
                            onPressed: () {
                              final t = Duration(
                                seconds: (_position.inSeconds + 10).clamp(
                                  0,
                                  _duration.inSeconds,
                                ),
                              );
                              _player.seek(t);
                              _lastValidPositionSec = t.inSeconds.toDouble();
                              _saveProgress();
                            },
                          ),
                        ],
                      ),
                      Column(
                        children: [
                          if (showNextEp)
                            Align(
                              alignment: Alignment.centerRight,
                              child: FilledButton.icon(
                                style: FilledButton.styleFrom(
                                  backgroundColor: const Color(0xFFE50914),
                                ),
                                onPressed: () async {
                                  await _saveProgress();
                                  setState(() {
                                    _currentVideo = _nextEpisode!;
                                    _lastValidPositionSec = 0.0;
                                    _pendingSeekSec = 0.0;
                                  });
                                  _openStream(initialCheck: true);
                                },
                                icon: const Icon(Icons.skip_next),
                                label: const Text('Next Episode'),
                              ),
                            ),
                          if (_scrubbing)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 8),
                              child: SeekSpritePreview(
                                spriteImage: _spriteImage,
                                spriteMeta: _spriteMeta,
                                positionSec: _scrubSec,
                                timestampText: _fmt(
                                  Duration(seconds: _scrubSec.round()),
                                ),
                              ),
                            ),
                          Slider(
                            value: (_scrubbing ? _scrubSec : curSec).clamp(
                              0.0,
                              maxSec,
                            ),
                            max: maxSec,
                            activeColor: const Color(0xFFE50914),
                            onChangeStart: (v) {
                              setState(() {
                                _scrubbing = true;
                                _scrubSec = v;
                              });
                            },
                            onChanged: (v) {
                              setState(() => _scrubSec = v);
                            },
                            onChangeEnd: (v) {
                              setState(() => _scrubbing = false);
                              _player.seek(Duration(seconds: v.round()));
                              _lastValidPositionSec = v;
                              _saveProgress();
                            },
                          ),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(
                                _fmt(_position),
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 12,
                                ),
                              ),
                              Text(
                                _fmt(_duration),
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 12,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
