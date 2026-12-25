import 'dart:async';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import '../services/api_client.dart';

class VideosScreen extends StatefulWidget {
  final CloudApiClient api;
  final String? activeDrive;
  final Future<void> Function(List<PlatformFile> files)? onAddVideos;

  const VideosScreen({super.key, required this.api, this.activeDrive, this.onAddVideos});

  @override
  State<VideosScreen> createState() => _VideosScreenState();
}

class _VideosScreenState extends State<VideosScreen> {
  bool _loading = true;
  bool _ffmpegAvailable = true;
  String _selectedCategory = '';
  String _searchQuery = '';
  List<String> _categories = [];
  List<Map<String, dynamic>> _continueWatching = [];
  List<Map<String, dynamic>> _items = [];
  int _total = 0;
  bool _loadingMore = false;
  final ScrollController _scrollCtrl = ScrollController();

  @override
  void initState() {
    super.initState();
    _loadVideos();
    _scrollCtrl.addListener(() {
      if (_scrollCtrl.position.pixels >= _scrollCtrl.position.maxScrollExtent - 300) {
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
      final data = await widget.api.getVideos(
        category: _selectedCategory,
        q: _searchQuery,
        limit: 60,
        offset: 0,
      );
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
    if (h > 0) return '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  Future<void> _openPlayer(Map<String, dynamic> video, {List<Map<String, dynamic>>? episodes}) async {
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

  Future<void> _openDetail(int videoId) async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => VideoDetailScreen(api: widget.api, videoId: videoId),
      ),
    );
    _loadVideos();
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
                  Expanded(
                    child: TextField(
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                      decoration: InputDecoration(
                        hintText: 'Search movies, anime, shows...',
                        hintStyle: const TextStyle(color: Colors.white54),
                        prefixIcon: const Icon(Icons.search, color: Colors.white54, size: 20),
                        filled: true,
                        fillColor: const Color(0xFF141414),
                        contentPadding: const EdgeInsets.symmetric(vertical: 0),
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
                  const SizedBox(width: 8),
                  FilledButton.icon(
                    style: FilledButton.styleFrom(backgroundColor: const Color(0xFFE50914), foregroundColor: Colors.white),
                    icon: const Icon(Icons.add, size: 16),
                    label: const Text('Add Video'),
                    onPressed: () async {
                      try {
                        final files = await FilePicker.pickFiles(
                          type: FileType.custom,
                          allowedExtensions: ['mp4', 'mkv', 'webm', 'mov', 'avi', 'm4v'],
                        );
                        if (files.isEmpty) return;
                        if (widget.onAddVideos != null) {
                          widget.onAddVideos!(files);
                        } else {
                          final drive = widget.activeDrive ?? 'HDD_2';
                          await widget.api.uploadFiles(drive, 'Media', files);
                          await widget.api.scanVideos();
                        }
                        Future.delayed(const Duration(seconds: 2), _loadVideos);
                      } catch (e) {
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Video add failed: $e')));
                        }
                      }
                    },
                  ),
                  const SizedBox(width: 6),
                  IconButton(
                    tooltip: 'Scan Videos',
                    style: IconButton.styleFrom(backgroundColor: const Color(0xFF141414)),
                    icon: const Icon(Icons.refresh, color: Colors.white),
                    onPressed: () async {
                      await widget.api.scanVideos();
                      Future.delayed(const Duration(seconds: 1), _loadVideos);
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
            if (_categories.isNotEmpty)
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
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
                  style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700),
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
                    final pos = (v['resume_position_seconds'] as num?)?.toDouble() ?? 0.0;
                    final progress = dur > 0 ? (pos / dur).clamp(0.0, 1.0) : 0.0;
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
                                    Image.network(
                                      widget.api.videoThumbnailUrl(v['id'] as int),
                                      fit: BoxFit.cover,
                                      errorBuilder: (_, _, _) => Container(color: const Color(0xFF141414)),
                                    ),
                                    Positioned(
                                      left: 0,
                                      right: 0,
                                      bottom: 0,
                                      child: LinearProgressIndicator(
                                        value: progress,
                                        minHeight: 3,
                                        backgroundColor: Colors.white24,
                                        valueColor: const AlwaysStoppedAnimation(Color(0xFFE50914)),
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
                              style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
            if (_loading)
              const Padding(
                padding: EdgeInsets.all(40),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (shelves.isEmpty)
              const Padding(
                padding: EdgeInsets.all(40),
                child: Center(
                  child: Text('No videos found. Tap refresh to scan.', style: TextStyle(color: Colors.white54)),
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
                        style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700),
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
                          final durStr = _fmtDuration(v['duration'] as num?);
                          final resStr = (v['resolution'] as String?) ?? '';
                          return GestureDetector(
                            onTap: () => _openDetail(v['id'] as int),
                            child: Container(
                              width: 170,
                              margin: const EdgeInsets.only(right: 10),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(10),
                                    child: SizedBox(
                                      width: 170,
                                      height: 98,
                                      child: Stack(
                                        fit: StackFit.expand,
                                        children: [
                                          Image.network(
                                            widget.api.videoThumbnailUrl(v['id'] as int),
                                            fit: BoxFit.cover,
                                            errorBuilder: (_, _, _) => Container(color: const Color(0xFF141414)),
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
                                    style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600),
                                  ),
                                ],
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
      decoration: BoxDecoration(color: Colors.black87, borderRadius: BorderRadius.circular(6)),
      child: Text(text, style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.w600)),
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
          Image.network(
            widget.api.videoThumbnailUrl(hero['id'] as int),
            fit: BoxFit.cover,
            errorBuilder: (_, _, _) => Container(color: const Color(0xFF141414)),
          ),
          Container(
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Colors.transparent, Color(0xCC0A0A0A), Color(0xFF0A0A0A)],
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
                  style: const TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    if (resStr.isNotEmpty) ...[_badge(resStr), const SizedBox(width: 6)],
                    if (durStr.isNotEmpty) ...[_badge(durStr), const SizedBox(width: 6)],
                    _badge((hero['folder_category'] as String?) ?? 'Video'),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        style: FilledButton.styleFrom(backgroundColor: Colors.white, foregroundColor: Colors.black),
                        onPressed: () => _openPlayer(hero),
                        icon: const Icon(Icons.play_arrow),
                        label: Text(pos > 5 ? 'Resume ${_fmtDuration(pos)}' : 'Play'),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton.tonalIcon(
                        style: FilledButton.styleFrom(backgroundColor: Colors.white12, foregroundColor: Colors.white),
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

  const VideoDetailScreen({super.key, required this.api, required this.videoId});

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
      if (mounted) setState(() { _video = d; _loading = false; });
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
      appBar: AppBar(backgroundColor: Colors.transparent, foregroundColor: Colors.white),
      body: _loading || v == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.only(bottom: 24),
              children: [
                AspectRatio(
                  aspectRatio: 16 / 9,
                  child: Image.network(widget.api.videoThumbnailUrl(v['id'] as int), fit: BoxFit.cover),
                ),
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        v['title'] as String? ?? '',
                        style: const TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.w800),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '${v['folder_category']} • ${_fmtDuration(v['duration'] as num?)} • ${v['resolution'] ?? ''} • ${v['codec'] ?? ''} • Watches: ${v['watch_count'] ?? 0}',
                        style: const TextStyle(color: Colors.white60, fontSize: 12),
                      ),
                      const SizedBox(height: 14),
                      SizedBox(
                        width: double.infinity,
                        height: 46,
                        child: FilledButton.icon(
                          style: FilledButton.styleFrom(backgroundColor: const Color(0xFFE50914), foregroundColor: Colors.white),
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
                          style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700),
                        ),
                        const SizedBox(height: 8),
                        ...episodes.map((ep) {
                          final isCurrent = ep['id'] == v['id'];
                          return ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: ClipRRect(
                              borderRadius: BorderRadius.circular(8),
                              child: Image.network(
                                widget.api.videoThumbnailUrl(ep['id'] as int),
                                width: 88,
                                height: 50,
                                fit: BoxFit.cover,
                                errorBuilder: (_, _, _) => Container(color: const Color(0xFF141414)),
                              ),
                            ),
                            title: Text(
                              ep['title'] as String? ?? '',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: isCurrent ? const Color(0xFFE50914) : Colors.white,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            subtitle: Text(
                              _fmtDuration(ep['duration'] as num?),
                              style: const TextStyle(color: Colors.white54, fontSize: 12),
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

class _VideoPlayerScreenState extends State<VideoPlayerScreen> {
  late final Player _player;
  late final VideoController _controller;
  late Map<String, dynamic> _currentVideo;

  bool _showControls = true;
  bool _subtitlesOn = true;
  bool _transcode = false;
  bool _isLandscape = false;
  BoxFit _fit = BoxFit.contain;
  double _speed = 1.0;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _playing = false;
  bool _didAutoResume = false;
  Timer? _hideTimer;
  Timer? _progressTimer;

  @override
  void initState() {
    super.initState();
    _currentVideo = Map<String, dynamic>.from(widget.video);
    _player = Player();
    _controller = VideoController(_player);

    _player.stream.position.listen((p) {
      if (mounted) setState(() => _position = p);
    });
    _player.stream.duration.listen((d) {
      if (mounted) setState(() => _duration = d);
      if (!_didAutoResume && d.inSeconds > 0) {
        _didAutoResume = true;
        final resume = (_currentVideo['resume_position_seconds'] as num?)?.toDouble() ?? 0.0;
        final completed = (_currentVideo['is_completed'] as int?) ?? 0;
        if (resume > 5 && completed == 0) {
          _player.seek(Duration(seconds: resume.round()));
        }
      }
    });
    _player.stream.playing.listen((pl) {
      if (mounted) setState(() => _playing = pl);
      if (!pl) _saveProgress();
    });

    _openStream();
    _progressTimer = Timer.periodic(const Duration(seconds: 7), (_) {
      if (_playing) _saveProgress();
    });
    _resetHideTimer();
  }

  Future<void> _openStream() async {
    _didAutoResume = false;
    final customUrl = _currentVideo['stream_url'] as String?;
    final id = (_currentVideo['id'] as int?) ?? 0;
    final url = customUrl ?? widget.api.videoStreamUrl(id, transcode: _transcode);
    await _player.open(Media(url));
    if (_subtitlesOn && customUrl == null && id > 0) {
      await _player.setSubtitleTrack(SubtitleTrack.uri(widget.api.videoSubtitleUrl(id)));
    }
  }

  Future<void> _saveProgress() async {
    final id = _currentVideo['id'] as int;
    await widget.api.saveVideoProgress(
      id,
      _position.inSeconds.toDouble(),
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
    final idx = widget.episodes.indexWhere((e) => e['id'] == _currentVideo['id']);
    if (idx >= 0 && idx + 1 < widget.episodes.length) {
      return widget.episodes[idx + 1];
    }
    return null;
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _progressTimer?.cancel();
    _saveProgress();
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

  @override
  Widget build(BuildContext context) {
    final maxSec = _duration.inSeconds > 0 ? _duration.inSeconds.toDouble() : 1.0;
    final curSec = _position.inSeconds.toDouble().clamp(0.0, maxSec);
    final showNextEp = _nextEpisode != null && _duration.inSeconds > 0 && _position.inSeconds >= _duration.inSeconds * 0.9;

    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        onTap: () {
          setState(() => _showControls = !_showControls);
          if (_showControls) _resetHideTimer();
        },
        onDoubleTapDown: (details) {
          final w = MediaQuery.of(context).size.width;
          final delta = details.localPosition.dx < w / 2 ? -10 : 10;
          _player.seek(Duration(seconds: (_position.inSeconds + delta).clamp(0, _duration.inSeconds)));
        },
        child: Stack(
          fit: StackFit.expand,
          children: [
            Center(child: Video(controller: _controller, fit: _fit, controls: NoVideoControls)),
            if (_showControls)
              Container(
                color: Colors.black54,
                padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                child: SafeArea(
                  child: Column(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Row(
                      children: [
                        IconButton(
                          icon: const Icon(Icons.arrow_back, color: Colors.white),
                          onPressed: () => Navigator.pop(context),
                        ),
                        Expanded(
                          child: Text(
                            _currentVideo['title'] as String? ?? '',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
                          ),
                        ),
                        IconButton(
                          icon: Icon(Icons.subtitles, color: _subtitlesOn ? const Color(0xFFE50914) : Colors.white70),
                          onPressed: () async {
                            setState(() => _subtitlesOn = !_subtitlesOn);
                            if (_subtitlesOn) {
                              await _player.setSubtitleTrack(SubtitleTrack.uri(widget.api.videoSubtitleUrl(_currentVideo['id'] as int)));
                            } else {
                              await _player.setSubtitleTrack(SubtitleTrack.no());
                            }
                          },
                        ),
                        IconButton(
                          icon: Icon(_fit == BoxFit.contain ? Icons.fit_screen : Icons.aspect_ratio, color: Colors.white),
                          onPressed: () => setState(() => _fit = _fit == BoxFit.contain ? BoxFit.cover : BoxFit.contain),
                        ),
                        IconButton(
                          tooltip: 'Rotate Horizontal',
                          icon: Icon(_isLandscape ? Icons.screen_lock_portrait : Icons.screen_rotation, color: Colors.white),
                          onPressed: () {
                            setState(() => _isLandscape = !_isLandscape);
                            if (_isLandscape) {
                              SystemChrome.setPreferredOrientations([
                                DeviceOrientation.landscapeLeft,
                                DeviceOrientation.landscapeRight,
                              ]);
                              SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
                            } else {
                              SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
                              SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
                            }
                          },
                        ),
                        TextButton(
                          onPressed: () {
                            const speeds = [0.75, 1.0, 1.25, 1.5, 2.0];
                            final next = speeds[(speeds.indexOf(_speed) + 1) % speeds.length];
                            setState(() => _speed = next);
                            _player.setRate(next);
                          },
                          child: Text('${_speed}x', style: const TextStyle(color: Colors.white)),
                        ),
                        if (_currentVideo['ffmpeg_available'] == true)
                          TextButton(
                            onPressed: () {
                              setState(() => _transcode = !_transcode);
                              _openStream();
                            },
                            child: Text(_transcode ? 'AAC' : 'Direct', style: const TextStyle(color: Colors.white)),
                          ),
                      ],
                    ),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        IconButton(
                          icon: const Icon(Icons.replay_10, color: Colors.white, size: 36),
                          onPressed: () => _player.seek(Duration(seconds: (_position.inSeconds - 10).clamp(0, _duration.inSeconds))),
                        ),
                        const SizedBox(width: 24),
                        IconButton(
                          icon: Icon(_playing ? Icons.pause_circle_filled : Icons.play_circle_filled, color: Colors.white, size: 62),
                          onPressed: () => _player.playOrPause(),
                        ),
                        const SizedBox(width: 24),
                        IconButton(
                          icon: const Icon(Icons.forward_10, color: Colors.white, size: 36),
                          onPressed: () => _player.seek(Duration(seconds: (_position.inSeconds + 10).clamp(0, _duration.inSeconds))),
                        ),
                      ],
                    ),
                    Column(
                      children: [
                        if (showNextEp)
                          Align(
                            alignment: Alignment.centerRight,
                            child: FilledButton.icon(
                              style: FilledButton.styleFrom(backgroundColor: const Color(0xFFE50914)),
                              onPressed: () async {
                                await _saveProgress();
                                setState(() => _currentVideo = _nextEpisode!);
                                _openStream();
                              },
                              icon: const Icon(Icons.skip_next),
                              label: const Text('Next Episode'),
                            ),
                          ),
                        Slider(
                          value: curSec,
                          max: maxSec,
                          activeColor: const Color(0xFFE50914),
                          onChanged: (v) => _player.seek(Duration(seconds: v.round())),
                        ),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(_fmt(_position), style: const TextStyle(color: Colors.white70, fontSize: 12)),
                            Text(_fmt(_duration), style: const TextStyle(color: Colors.white70, fontSize: 12)),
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
