import 'package:flutter/material.dart';
import '../core/app_theme.dart';
import '../services/api_client.dart';
import '../widgets/auth_network_image.dart';
import '../widgets/date_scrollbar.dart';
import '../widgets/dialogs.dart';
import '../widgets/skeleton_loaders.dart';
import 'photo_map_screen.dart';
import 'similar_photos_screen.dart';
import 'videos_screen.dart';

class PhotosScreen extends StatefulWidget {
  final CloudApiClient api;
  final String? activeDrive;
  final int photoTotal;
  final List<dynamic> photoGroups;
  final List<dynamic> photoItems;
  final ScrollController scrollController;
  final bool appLoading;
  final bool selectingPhotos;
  final Set<int> selectedPhotoIds;
  final Color mutedBg;
  final Color mutedFg;
  final int? initialPhotoId;
  final VoidCallback? onInitialPhotoOpened;
  final VoidCallback onBack;
  final Future<void> Function() onRefresh;
  final VoidCallback onSync;
  final ValueChanged<int> onToggleSelect;
  final VoidCallback onEnterSelection;
  final VoidCallback onSelectAllToggle;
  final VoidCallback onCancelSelection;
  final VoidCallback onDownloadSelected;
  final VoidCallback onDeleteSelected;
  final Future<void> Function() onAfterSingleDelete;

  const PhotosScreen({
    super.key,
    required this.api,
    this.activeDrive,
    required this.photoTotal,
    required this.photoGroups,
    required this.photoItems,
    required this.scrollController,
    required this.appLoading,
    required this.selectingPhotos,
    required this.selectedPhotoIds,
    required this.mutedBg,
    required this.mutedFg,
    this.initialPhotoId,
    this.onInitialPhotoOpened,
    required this.onBack,
    required this.onRefresh,
    required this.onSync,
    required this.onToggleSelect,
    required this.onEnterSelection,
    required this.onSelectAllToggle,
    required this.onCancelSelection,
    required this.onDownloadSelected,
    required this.onDeleteSelected,
    required this.onAfterSingleDelete,
  });

  @override
  State<PhotosScreen> createState() => _PhotosScreenState();
}

class _PhotosScreenState extends State<PhotosScreen> {
  int? _openedInitialId;
  int _prefetchEpoch = 0;
  bool _isFastFling = false;
  int _lastVisibleGlobalIdx = 0;
  final Set<int> _prefetchedIds = {};

  String _mode = 'all'; // all | albums | favorites | archive
  int? _selectedAlbumId;
  String? _selectedAlbumName;
  bool _localLoading = false;
  int _localTotal = 0;
  List<dynamic> _localGroups = [];
  List<dynamic> _localItems = [];
  List<dynamic> _albums = [];
  List<dynamic> _memories = [];
  List<dynamic> _timelineBuckets = [];

  @override
  void initState() {
    super.initState();
    _loadExtras();
    _tryOpenInitialPhoto();
  }

  @override
  void didUpdateWidget(covariant PhotosScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialPhotoId != oldWidget.initialPhotoId) {
      _openedInitialId = null;
    }
    _tryOpenInitialPhoto();
  }

  @override
  void dispose() {
    _prefetchEpoch++;
    widget.api.enforceThumbnailCacheLimit();
    super.dispose();
  }

  String get _driveFilter => widget.activeDrive ?? 'ALL';

  Future<void> _loadExtras() async {
    try {
      final results = await Future.wait([
        widget.api.getPhotoMemories(),
        widget.api.getPhotosTimelineIndex(
          _driveFilter,
          favorite: _mode == 'favorites' ? true : null,
          archived: _mode == 'archive' ? true : null,
          albumId: _selectedAlbumId,
        ),
      ]);
      if (mounted) {
        setState(() {
          _memories = results[0] as List<dynamic>;
          _timelineBuckets = ((results[1] as Map<String, dynamic>)['buckets'] as List<dynamic>?) ?? [];
        });
      }
    } catch (_) {}
  }

  Future<void> _loadFilteredView({int offset = 0}) async {
    setState(() => _localLoading = true);
    try {
      if (_mode == 'albums' && _selectedAlbumId == null) {
        final albs = await widget.api.getPhotoAlbums();
        if (mounted) {
          setState(() {
            _albums = albs;
            _localLoading = false;
          });
        }
        return;
      }

      final data = await widget.api.getPhotos(
        _driveFilter,
        favorite: _mode == 'favorites' ? true : null,
        archived: _mode == 'archive' ? true : null,
        albumId: _selectedAlbumId,
        limit: 60,
        offset: offset,
      );
      final idxData = await widget.api.getPhotosTimelineIndex(
        _driveFilter,
        favorite: _mode == 'favorites' ? true : null,
        archived: _mode == 'archive' ? true : null,
        albumId: _selectedAlbumId,
      );
      if (mounted) {
        setState(() {
          _localTotal = (data['total'] as int?) ?? 0;
          _localGroups = (data['groups'] as List<dynamic>?) ?? [];
          _localItems = (data['items'] as List<dynamic>?) ?? [];
          _timelineBuckets = (idxData['buckets'] as List<dynamic>?) ?? [];
          _localLoading = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _localLoading = false);
    }
  }

  Future<void> _jumpToBucket(int startOffset) async {
    await _loadFilteredView(offset: startOffset);
    if (widget.scrollController.hasClients) {
      widget.scrollController.jumpTo(0);
    }
  }

  bool get _usingLocalFeed =>
      _mode != 'all' || _selectedAlbumId != null || _localItems.isNotEmpty;

  int get _effectiveTotal => _usingLocalFeed ? _localTotal : widget.photoTotal;
  List<dynamic> get _effectiveGroups => _usingLocalFeed ? _localGroups : widget.photoGroups;
  List<dynamic> get _effectiveItems => _usingLocalFeed ? _localItems : widget.photoItems;

  void _tryOpenInitialPhoto() {
    final targetId = widget.initialPhotoId;
    if (targetId == null || _openedInitialId == targetId || widget.appLoading) return;
    final idx = _effectiveItems.indexWhere((p) => p['id'] == targetId);
    if (idx >= 0) {
      _openedInitialId = targetId;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        widget.onInitialPhotoOpened?.call();
        _openPhotoViewer(context, idx);
      });
    }
  }

  void _schedulePrefetchAround(int anchorIdx) {
    final items = _effectiveItems;
    if (_isFastFling || items.isEmpty) return;
    final epoch = ++_prefetchEpoch;
    final end = (anchorIdx + 14).clamp(0, items.length);
    final urls = <String>[];
    for (int i = anchorIdx + 1; i < end; i++) {
      final pid = items[i]['id'] as int?;
      if (pid != null && _prefetchedIds.add(pid)) {
        urls.add(api.photoThumbUrl(pid));
      }
    }
    if (urls.isEmpty) return;
    Future(() async {
      const maxConcurrent = 4;
      for (int i = 0; i < urls.length; i += maxConcurrent) {
        if (!mounted || epoch != _prefetchEpoch || _isFastFling) return;
        final batch = urls.sublist(i, (i + maxConcurrent).clamp(0, urls.length));
        await Future.wait(
          batch.map((u) => api.pinnedCacheManager
              .downloadFile(u, authHeaders: api.authHeaders)
              .then<void>((_) {}, onError: (_) {})),
        );
      }
    });
  }

  Future<void> _showAddToAlbumDialog(List<int> mediaIds) async {
    if (mediaIds.isEmpty) return;
    List<dynamic> albums = [];
    try {
      albums = await api.getPhotoAlbums();
    } catch (_) {}
    if (!mounted) return;

    final nameCtrl = TextEditingController();
    await showDialog<void>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Add to Album'),
        content: SizedBox(
          width: 300,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: nameCtrl,
                      decoration: const InputDecoration(hintText: 'New album name'),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.add_circle, color: AppColors.accent),
                    onPressed: () async {
                      final nm = nameCtrl.text.trim();
                      if (nm.isEmpty) return;
                      await api.createPhotoAlbum(nm, mediaIds);
                      if (d.mounted) Navigator.pop(d);
                      if (mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Added to "$nm"')));
                      }
                    },
                  ),
                ],
              ),
              if (albums.isNotEmpty) ...[
                const SizedBox(height: 10),
                const Divider(height: 1),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 200),
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: albums.length,
                    itemBuilder: (_, idx) {
                      final a = albums[idx] as Map<String, dynamic>;
                      return ListTile(
                        dense: true,
                        leading: const Icon(Icons.photo_album_outlined),
                        title: Text(a['name'] as String? ?? ''),
                        subtitle: Text('${a['count'] ?? 0} items'),
                        onTap: () async {
                          await api.addPhotosToAlbum(a['id'] as int, mediaIds);
                          if (d.mounted) Navigator.pop(d);
                          if (mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text('Added to "${a['name']}"')),
                            );
                          }
                        },
                      );
                    },
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d), child: const Text('Close')),
        ],
      ),
    );
  }

  Future<void> _showPhotoDetailsSheet(BuildContext ctx, int photoId) async {
    showModalBottomSheet(
      context: ctx,
      backgroundColor: const Color(0xFF101014),
      builder: (_) => FutureBuilder<Map<String, dynamic>>(
        future: api.getPhotoDetails(photoId),
        builder: (_, snap) {
          if (!snap.hasData) {
            return const SizedBox(height: 220, child: Center(child: CircularProgressIndicator()));
          }
          final d = snap.data!;
          final exif = (d['exif'] as Map<String, dynamic>?) ?? {};
          final lat = d['lat'] as num?;
          final lon = d['lon'] as num?;
          final cam = [exif['camera_make'], exif['camera_model']].where((e) => (e ?? '').toString().isNotEmpty).join(' ');
          final specs = [
            exif['focal_length'],
            exif['aperture'],
            exif['shutter_speed'],
            exif['iso'] != null ? 'ISO ${exif['iso']}' : null,
          ].where((e) => (e ?? '').toString().isNotEmpty).join(' · ');

          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
              child: ListView(
                shrinkWrap: true,
                children: [
                  Text(d['filename'] as String? ?? 'Details', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                  const SizedBox(height: 10),
                  _detailRow('Taken', d['taken_at']?.toString() ?? ''),
                  _detailRow('Resolution', '${d['width'] ?? 0} × ${d['height'] ?? 0}'),
                  _detailRow('File Size', AppFormatters.fmtBytes((d['size_bytes'] as int?) ?? 0)),
                  _detailRow('Path', '${d['drive']}/${d['rel_path']}'),
                  if (cam.isNotEmpty) _detailRow('Camera', cam),
                  if ((exif['lens'] ?? '').toString().isNotEmpty) _detailRow('Lens', exif['lens'].toString()),
                  if (specs.isNotEmpty) _detailRow('Exposure', specs),
                  if (lat != null && lon != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Row(
                        children: [
                          Expanded(child: _detailRow('GPS', '${lat.toStringAsFixed(5)}, ${lon.toStringAsFixed(5)}')),
                          TextButton.icon(
                            onPressed: () {
                              Navigator.pop(ctx);
                              Navigator.of(context).push(
                                MaterialPageRoute(
                                  builder: (_) => PhotoMapScreen(
                                    api: api,
                                    initialLat: lat.toDouble(),
                                    initialLon: lon.toDouble(),
                                  ),
                                ),
                              );
                            },
                            icon: const Icon(Icons.map_outlined, size: 16),
                            label: const Text('View on Map'),
                          ),
                        ],
                      ),
                    ),
                  _detailRow('SHA-256', (d['sha256'] as String? ?? '').isNotEmpty ? d['sha256'].toString() : 'N/A'),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _detailRow(String k, String v) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(width: 92, child: Text(k, style: TextStyle(fontSize: 12, color: mutedFg))),
          Expanded(child: Text(v, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500))),
        ],
      ),
    );
  }

  CloudApiClient get api => widget.api;
  Color get mutedBg => widget.mutedBg;
  Color get mutedFg => widget.mutedFg;

  @override
  Widget build(BuildContext context) {
    final items = _effectiveItems;
    final groups = _effectiveGroups;
    final total = _effectiveTotal;

    return Column(
      key: const ValueKey('photos'),
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 6),
          child: widget.selectingPhotos
              ? Row(
                  children: [
                    Text('${widget.selectedPhotoIds.length} selected', style: const TextStyle(fontWeight: FontWeight.w600)),
                    const Spacer(),
                    TextButton(
                      onPressed: widget.onSelectAllToggle,
                      child: Text(widget.selectedPhotoIds.length == items.length ? 'Clear' : 'All'),
                    ),
                    TextButton(onPressed: widget.onCancelSelection, child: const Text('Cancel')),
                    if (!api.isReadOnly) ...[
                      IconButton(
                        tooltip: 'Favorite selected',
                        icon: const Icon(Icons.favorite_border, color: Colors.pinkAccent),
                        onPressed: widget.selectedPhotoIds.isEmpty
                            ? null
                            : () async {
                                for (final id in widget.selectedPhotoIds) {
                                  await api.togglePhotoFavorite(id, value: true);
                                }
                                widget.onCancelSelection();
                                if (_mode != 'all') await _loadFilteredView();
                              },
                      ),
                      IconButton(
                        tooltip: 'Add to Album',
                        icon: const Icon(Icons.photo_album_outlined, color: Color(0xFF38BDF8)),
                        onPressed: widget.selectedPhotoIds.isEmpty
                            ? null
                            : () => _showAddToAlbumDialog(widget.selectedPhotoIds.toList()),
                      ),
                      IconButton(
                        tooltip: 'Archive selected',
                        icon: const Icon(Icons.archive_outlined, color: Colors.amber),
                        onPressed: widget.selectedPhotoIds.isEmpty
                            ? null
                            : () async {
                                for (final id in widget.selectedPhotoIds) {
                                  await api.togglePhotoArchive(id, value: _mode != 'archive');
                                }
                                widget.onCancelSelection();
                                await widget.onRefresh();
                                if (_mode != 'all') await _loadFilteredView();
                              },
                      ),
                    ],
                    IconButton(
                      tooltip: 'Download selected',
                      icon: const Icon(Icons.download_outlined, color: Color(0xFF38BDF8)),
                      onPressed: widget.selectedPhotoIds.isEmpty ? null : widget.onDownloadSelected,
                    ),
                    if (!api.isReadOnly)
                      IconButton(
                        tooltip: 'Move to Trash',
                        icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
                        onPressed: widget.selectedPhotoIds.isEmpty ? null : widget.onDeleteSelected,
                      ),
                  ],
                )
              : Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.arrow_back, size: 20),
                      onPressed: () {
                        if (_selectedAlbumId != null) {
                          setState(() {
                            _selectedAlbumId = null;
                            _selectedAlbumName = null;
                            _localItems = [];
                            _localGroups = [];
                          });
                          _loadFilteredView();
                        } else {
                          widget.onBack();
                        }
                      },
                    ),
                    Expanded(
                      child: Text(
                        _selectedAlbumName != null ? '$_selectedAlbumName • $total' : 'Gallery • $total items',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13, color: mutedFg),
                      ),
                    ),
                    IconButton(
                      tooltip: 'Photo Map',
                      icon: const Icon(Icons.map_outlined, size: 20),
                      onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute(builder: (_) => PhotoMapScreen(api: api)),
                      ),
                    ),
                    if (!api.isReadOnly)
                      IconButton(
                        tooltip: 'Similar Photos',
                        icon: const Icon(Icons.burst_mode_outlined, size: 20),
                        onPressed: () => Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => SimilarPhotosScreen(
                              api: api,
                              onChanged: () async {
                                await widget.onRefresh();
                                if (_mode != 'all') await _loadFilteredView();
                              },
                            ),
                          ),
                        ),
                      ),
                    if (items.isNotEmpty)
                      TextButton(
                        onPressed: widget.onEnterSelection,
                        child: const Text('Select'),
                      ),
                    if (!api.isReadOnly)
                      FilledButton.icon(
                        onPressed: widget.onSync,
                        icon: const Icon(Icons.add, size: 16),
                        label: const Text('Sync'),
                      ),
                  ],
                ),
        ),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(18, 0, 18, 6),
          child: Row(
            children: [
              _modeChip('All', 'all'),
              const SizedBox(width: 6),
              _modeChip('Albums', 'albums'),
              const SizedBox(width: 6),
              _modeChip('Favorites', 'favorites'),
              const SizedBox(width: 6),
              _modeChip('Archive', 'archive'),
            ],
          ),
        ),
        Expanded(
          child: (widget.appLoading || _localLoading)
              ? const PhotoGridSkeleton()
              : (_mode == 'albums' && _selectedAlbumId == null)
                  ? _buildAlbumsGrid()
                  : groups.isEmpty
                      ? Center(child: Text('No items in this view.', style: TextStyle(color: mutedFg)))
                      : Stack(
                          children: [
                            RefreshIndicator(
                              onRefresh: () async {
                                await widget.onRefresh();
                                await _loadExtras();
                                if (_usingLocalFeed) await _loadFilteredView();
                              },
                              child: NotificationListener<ScrollNotification>(
                                onNotification: (notif) {
                                  if (notif is ScrollUpdateNotification) {
                                    final delta = (notif.scrollDelta ?? 0).abs();
                                    if (delta > 45 && !_isFastFling) {
                                      _isFastFling = true;
                                      _prefetchEpoch++;
                                    }
                                  } else if (notif is ScrollEndNotification) {
                                    _isFastFling = false;
                                    _schedulePrefetchAround(_lastVisibleGlobalIdx);
                                  }
                                  return false;
                                },
                                child: CustomScrollView(
                                  controller: widget.scrollController,
                                  slivers: [
                                    if (_mode == 'all' && _memories.isNotEmpty)
                                      SliverToBoxAdapter(child: _buildMemoriesStrip()),
                                    for (final rawGrp in groups) ...[
                                      SliverPadding(
                                        padding: const EdgeInsets.fromLTRB(18, 10, 18, 4),
                                        sliver: SliverToBoxAdapter(
                                          child: Row(
                                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                            children: [
                                              Text((rawGrp as Map<String, dynamic>)['date'] as String, style: TextStyle(fontSize: 12, color: mutedFg)),
                                              Text('${(rawGrp['items'] as List<dynamic>).length}', style: TextStyle(fontSize: 12, color: mutedFg)),
                                            ],
                                          ),
                                        ),
                                      ),
                                      SliverPadding(
                                        padding: const EdgeInsets.symmetric(horizontal: 18),
                                        sliver: SliverGrid(
                                          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                                            crossAxisCount: MediaQuery.sizeOf(context).width >= 1050
                                                ? 7
                                                : (MediaQuery.sizeOf(context).width >= 720 ? 5 : 3),
                                            mainAxisSpacing: 2,
                                            crossAxisSpacing: 2,
                                          ),
                                          delegate: SliverChildBuilderDelegate(
                                            (_, idx) {
                                              final grpItems = rawGrp['items'] as List<dynamic>;
                                              final item = grpItems[idx] as Map<String, dynamic>;
                                              final pid = item['id'] as int;
                                              final isVideo = item['media_type'] == 'video';
                                              final isFav = item['is_favorite'] == 1 || item['is_favorite'] == true;
                                              final isSelected = widget.selectedPhotoIds.contains(pid);
                                              final globalIdx = items.indexWhere((p) => p['id'] == pid);
                                              if (globalIdx >= 0) {
                                                _lastVisibleGlobalIdx = globalIdx;
                                              }
                                              return GestureDetector(
                                                onLongPress: () => widget.onToggleSelect(pid),
                                                onTap: () {
                                                  if (widget.selectingPhotos) {
                                                    widget.onToggleSelect(pid);
                                                  } else {
                                                    _openPhotoViewer(context, globalIdx >= 0 ? globalIdx : 0, sourceItems: items);
                                                  }
                                                },
                                                child: Container(
                                                  decoration: BoxDecoration(
                                                    borderRadius: BorderRadius.circular(10),
                                                    border: isSelected
                                                        ? Border.all(color: const Color(0xFF38BDF8), width: 3)
                                                        : null,
                                                  ),
                                                  child: ClipRRect(
                                                    borderRadius: BorderRadius.circular(isSelected ? 7 : 10),
                                                    child: Stack(
                                                      fit: StackFit.expand,
                                                      children: [
                                                        AuthNetworkImage(
                                                          url: api.photoThumbUrl(pid),
                                                          api: api,
                                                          memCacheWidth: 400,
                                                          fit: BoxFit.cover,
                                                          placeholder: (_, _) => Container(color: mutedBg),
                                                          errorWidget: (_, _, _) => Container(
                                                            color: mutedBg,
                                                            child: Icon(
                                                              isVideo ? Icons.videocam_outlined : Icons.broken_image_outlined,
                                                              size: 22,
                                                              color: Colors.white38,
                                                            ),
                                                          ),
                                                        ),
                                                        if (isFav)
                                                          const Positioned(
                                                            bottom: 5,
                                                            left: 5,
                                                            child: Icon(Icons.favorite, size: 15, color: Colors.pinkAccent),
                                                          ),
                                                        if (isVideo)
                                                          const Positioned(
                                                            bottom: 5,
                                                            right: 5,
                                                            child: Icon(Icons.play_circle_filled, size: 20, color: Colors.white),
                                                          ),
                                                        if (widget.selectingPhotos)
                                                          Positioned(
                                                            top: 6,
                                                            right: 6,
                                                            child: Container(
                                                              width: 22,
                                                              height: 22,
                                                              decoration: BoxDecoration(
                                                                shape: BoxShape.circle,
                                                                color: isSelected ? const Color(0xFF38BDF8) : Colors.black45,
                                                                border: Border.all(color: Colors.white, width: 1.5),
                                                              ),
                                                              child: isSelected
                                                                  ? const Icon(Icons.check, size: 14, color: Colors.black)
                                                                  : null,
                                                            ),
                                                          ),
                                                      ],
                                                    ),
                                                  ),
                                                ),
                                              );
                                            },
                                            childCount: (rawGrp['items'] as List<dynamic>).length,
                                          ),
                                        ),
                                      ),
                                    ],
                                    const SliverPadding(padding: EdgeInsets.only(bottom: 24)),
                                  ],
                                ),
                              ),
                            ),
                            Positioned(
                              top: 8,
                              bottom: 8,
                              right: 0,
                              child: DateScrollbar(
                                buckets: _timelineBuckets,
                                totalItems: total,
                                onJumpToBucket: (off, _) => _jumpToBucket(off),
                              ),
                            ),
                          ],
                        ),
        ),
      ],
    );
  }

  Widget _modeChip(String label, String value) {
    final sel = _mode == value;
    return ChoiceChip(
      label: Text(label, style: const TextStyle(fontSize: 12)),
      selected: sel,
      onSelected: (_) {
        setState(() {
          _mode = value;
          _selectedAlbumId = null;
          _selectedAlbumName = null;
          _localItems = [];
          _localGroups = [];
        });
        if (value == 'all') {
          _loadExtras();
        } else {
          _loadFilteredView();
        }
      },
    );
  }

  Widget _buildMemoriesStrip() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 8, 18, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('MEMORIES', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: mutedFg, letterSpacing: 1.0)),
          const SizedBox(height: 8),
          SizedBox(
            height: 112,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: _memories.length,
              separatorBuilder: (_, _) => const SizedBox(width: 10),
              itemBuilder: (_, idx) {
                final m = _memories[idx] as Map<String, dynamic>;
                final mItems = (m['items'] as List<dynamic>? ?? []);
                if (mItems.isEmpty) return const SizedBox.shrink();
                final first = mItems.first as Map<String, dynamic>;
                return GestureDetector(
                  onTap: () => _openPhotoViewer(context, 0, sourceItems: mItems),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(14),
                    child: SizedBox(
                      width: 146,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          AuthNetworkImage(
                            url: api.photoThumbUrl(first['id'] as int),
                            api: api,
                            memCacheWidth: 400,
                            fit: BoxFit.cover,
                          ),
                          Container(
                            decoration: const BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [Colors.transparent, Colors.black87],
                              ),
                            ),
                          ),
                          Positioned(
                            left: 8,
                            right: 8,
                            bottom: 8,
                            child: Text(
                              '${m['label']} (${mItems.length})',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w700),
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
      ),
    );
  }

  Widget _buildAlbumsGrid() {
    return Column(
      children: [
        if (!api.isReadOnly)
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 4, 18, 8),
            child: Align(
              alignment: Alignment.centerRight,
              child: FilledButton.icon(
                onPressed: () async {
                  final ctrl = TextEditingController();
                  final ok = await showDialog<bool>(
                    context: context,
                    builder: (d) => AlertDialog(
                      title: const Text('Create Album'),
                      content: TextField(controller: ctrl, autofocus: true, decoration: const InputDecoration(hintText: 'Album name')),
                      actions: [
                        TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
                        FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('Create')),
                      ],
                    ),
                  );
                  if (ok == true && ctrl.text.trim().isNotEmpty) {
                    await api.createPhotoAlbum(ctrl.text.trim(), const []);
                    await _loadFilteredView();
                  }
                },
                icon: const Icon(Icons.add, size: 16),
                label: const Text('New Album'),
              ),
            ),
          ),
        Expanded(
          child: _albums.isEmpty
              ? Center(child: Text('No albums yet', style: TextStyle(color: mutedFg)))
              : GridView.builder(
                  padding: const EdgeInsets.fromLTRB(18, 4, 18, 24),
                  itemCount: _albums.length,
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: MediaQuery.sizeOf(context).width >= 840 ? 4 : 2,
                    mainAxisSpacing: 12,
                    crossAxisSpacing: 12,
                    childAspectRatio: 0.92,
                  ),
                  itemBuilder: (_, idx) {
                    final a = _albums[idx] as Map<String, dynamic>;
                    final coverId = a['cover_media_id'] as int?;
                    return GestureDetector(
                      onTap: () {
                        setState(() {
                          _selectedAlbumId = a['id'] as int;
                          _selectedAlbumName = a['name'] as String?;
                        });
                        _loadFilteredView();
                      },
                      onLongPress: api.isReadOnly
                          ? null
                          : () async {
                              final ok = await showDialog<bool>(
                                context: context,
                                builder: (d) => AlertDialog(
                                  title: const Text('Delete Album?'),
                                  content: Text('Delete album "${a['name']}"? Photos stay in your gallery.'),
                                  actions: [
                                    TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
                                    FilledButton(
                                      style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
                                      onPressed: () => Navigator.pop(d, true),
                                      child: const Text('Delete'),
                                    ),
                                  ],
                                ),
                              );
                              if (ok == true) {
                                await api.deletePhotoAlbum(a['id'] as int);
                                await _loadFilteredView();
                              }
                            },
                      child: Container(
                        decoration: BoxDecoration(
                          color: mutedBg,
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(color: Colors.white10),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: coverId != null
                                  ? AuthNetworkImage(
                                      url: api.photoThumbUrl(coverId),
                                      api: api,
                                      memCacheWidth: 400,
                                      width: double.infinity,
                                      fit: BoxFit.cover,
                                    )
                                  : const Center(child: Icon(Icons.photo_album_outlined, size: 36, color: Colors.white38)),
                            ),
                            Padding(
                              padding: const EdgeInsets.all(10),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(a['name'] as String? ?? '', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w700)),
                                  Text('${a['count'] ?? 0} item(s)', style: TextStyle(fontSize: 11, color: mutedFg)),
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
    );
  }

  void _openPhotoViewer(BuildContext context, int initialIndex, {List<dynamic>? sourceItems}) {
    final viewerItems = List<dynamic>.from(sourceItems ?? _effectiveItems);
    int currentIdx = initialIndex.clamp(0, (viewerItems.length - 1).clamp(0, viewerItems.length));
    final pageCtrl = PageController(initialPage: currentIdx);
    Navigator.of(context).push(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setViewerState) {
            final cur = (viewerItems.isNotEmpty && currentIdx < viewerItems.length)
                ? viewerItems[currentIdx] as Map<String, dynamic>
                : null;
            final isFav = cur != null && (cur['is_favorite'] == 1 || cur['is_favorite'] == true);
            final isArch = cur != null && (cur['is_archived'] == 1 || cur['is_archived'] == true);

            return Scaffold(
              backgroundColor: Colors.black,
              appBar: AppBar(
                backgroundColor: Colors.black,
                foregroundColor: Colors.white,
                title: Text(
                  cur?['taken_at'] as String? ?? '',
                  style: const TextStyle(fontSize: 13, color: Colors.white70),
                ),
                actions: [
                  if (cur != null)
                    IconButton(
                      tooltip: 'Info & EXIF',
                      icon: const Icon(Icons.info_outline),
                      onPressed: () => _showPhotoDetailsSheet(ctx, cur['id'] as int),
                    ),
                  if (cur != null && !api.isReadOnly) ...[
                    IconButton(
                      tooltip: isFav ? 'Unfavorite' : 'Favorite',
                      icon: Icon(
                        isFav ? Icons.favorite : Icons.favorite_border,
                        color: isFav ? Colors.pinkAccent : Colors.white,
                      ),
                      onPressed: () async {
                        final next = await api.togglePhotoFavorite(cur['id'] as int);
                        setViewerState(() => cur['is_favorite'] = next ? 1 : 0);
                        if (mounted) setState(() {});
                      },
                    ),
                    IconButton(
                      tooltip: 'Add to Album',
                      icon: const Icon(Icons.photo_album_outlined),
                      onPressed: () => _showAddToAlbumDialog([cur['id'] as int]),
                    ),
                    IconButton(
                      tooltip: isArch ? 'Unarchive' : 'Archive',
                      icon: Icon(isArch ? Icons.unarchive_outlined : Icons.archive_outlined),
                      onPressed: () async {
                        await api.togglePhotoArchive(cur['id'] as int);
                        await widget.onRefresh();
                        if (_usingLocalFeed) await _loadFilteredView();
                        if (ctx.mounted) Navigator.pop(ctx);
                      },
                    ),
                    IconButton(
                      icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
                      onPressed: () async {
                        final ok = await showDialog<bool>(
                          context: ctx,
                          builder: (d) => AlertDialog(
                            title: const Text('Delete Photo'),
                            content: Text('Move "${cur['filename']}" to Recycle Bin?'),
                            actions: [
                              TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
                              FilledButton(
                                style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
                                onPressed: () => Navigator.pop(d, true),
                                child: const Text('Delete'),
                              ),
                            ],
                          ),
                        );
                        if (ok != true) return;
                        final fname = (cur['filename'] as String?) ?? 'item';
                        final trashId = await api.deletePhoto(cur['id'] as int);
                        viewerItems.removeAt(currentIdx);
                        await widget.onAfterSingleDelete();
                        if (_usingLocalFeed) await _loadFilteredView();
                        if (!ctx.mounted) return;
                        if (viewerItems.isEmpty) {
                          Navigator.pop(ctx);
                          if (context.mounted) {
                            showUndoTrashSnackBar(
                              context,
                              api: api,
                              trashId: trashId,
                              label: fname,
                              onRestored: widget.onAfterSingleDelete,
                            );
                          }
                        } else {
                          setViewerState(() {
                            if (currentIdx >= viewerItems.length) {
                              currentIdx = viewerItems.length - 1;
                            }
                          });
                          showUndoTrashSnackBar(
                            ctx,
                            api: api,
                            trashId: trashId,
                            label: fname,
                            onRestored: widget.onAfterSingleDelete,
                          );
                        }
                      },
                    ),
                  ],
                ],
              ),
              body: PageView.builder(
                controller: pageCtrl,
                itemCount: viewerItems.length,
                onPageChanged: (i) => setViewerState(() => currentIdx = i),
                itemBuilder: (_, idx) {
                  final item = viewerItems[idx] as Map<String, dynamic>;
                  if (item['media_type'] == 'video') {
                    void openVideo() {
                      Navigator.of(ctx).push(
                        MaterialPageRoute(
                          fullscreenDialog: true,
                          builder: (_) => VideoPlayerScreen(
                            api: api,
                            video: {
                              'id': item['id'],
                              'title': item['filename'] ?? 'Video',
                              'stream_url': api.photoFullUrl(item['id'] as int),
                              'resume_position_seconds': 0,
                              'is_completed': 0,
                              'ffmpeg_available': false,
                            },
                          ),
                        ),
                      );
                    }

                    return Center(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            GestureDetector(
                              onTap: openVideo,
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(18),
                                child: Stack(
                                  alignment: Alignment.center,
                                  children: [
                                    AspectRatio(
                                      aspectRatio: 16 / 9,
                                      child: AuthNetworkImage(
                                        url: api.photoThumbUrl(item['id'] as int),
                                        api: api,
                                        fit: BoxFit.cover,
                                        placeholder: (_, _) => Container(
                                          color: const Color(0xFF1E293B),
                                          child: const Center(child: CircularProgressIndicator()),
                                        ),
                                        errorWidget: (_, _, _) => Container(
                                          color: const Color(0xFF1E293B),
                                          child: const Icon(Icons.movie_outlined, size: 56, color: Colors.white38),
                                        ),
                                      ),
                                    ),
                                    Container(
                                      width: 68,
                                      height: 68,
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        color: Colors.black.withValues(alpha: 0.65),
                                        border: Border.all(color: Colors.white70, width: 2),
                                      ),
                                      child: const Icon(Icons.play_arrow_rounded, size: 40, color: Colors.white),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(height: 16),
                            Text(
                              (item['filename'] as String?) ?? 'Video',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                              style: const TextStyle(color: Colors.white70, fontSize: 13),
                            ),
                            const SizedBox(height: 12),
                            FilledButton.icon(
                              onPressed: openVideo,
                              icon: const Icon(Icons.play_arrow),
                              label: const Text('Play Video'),
                            ),
                          ],
                        ),
                      ),
                    );
                  }
                  return InteractiveViewer(
                    child: Center(
                      child: AuthNetworkImage(
                        url: api.photoFullUrl(item['id'] as int),
                        api: api,
                        fit: BoxFit.contain,
                        placeholder: (_, _) => const CircularProgressIndicator(),
                        errorWidget: (_, _, _) => const Icon(Icons.broken_image, color: Colors.white54, size: 48),
                      ),
                    ),
                  );
                },
              ),
            );
          },
        ),
      ),
    );
  }
}
