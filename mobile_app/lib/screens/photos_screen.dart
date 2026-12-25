import 'package:flutter/material.dart';
import '../services/api_client.dart';
import 'videos_screen.dart';

class PhotosScreen extends StatelessWidget {
  final CloudApiClient api;
  final int photoTotal;
  final List<dynamic> photoGroups;
  final List<dynamic> photoItems;
  final ScrollController scrollController;
  final bool appLoading;
  final bool selectingPhotos;
  final Set<int> selectedPhotoIds;
  final Color mutedBg;
  final Color mutedFg;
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
    required this.photoTotal,
    required this.photoGroups,
    required this.photoItems,
    required this.scrollController,
    required this.appLoading,
    required this.selectingPhotos,
    required this.selectedPhotoIds,
    required this.mutedBg,
    required this.mutedFg,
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
  Widget build(BuildContext context) {
    return Column(
      key: const ValueKey('photos'),
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 6),
          child: selectingPhotos
              ? Row(
                  children: [
                    Text('${selectedPhotoIds.length} selected', style: const TextStyle(fontWeight: FontWeight.w600)),
                    const Spacer(),
                    TextButton(
                      onPressed: onSelectAllToggle,
                      child: Text(selectedPhotoIds.length == photoItems.length ? 'Clear' : 'All'),
                    ),
                    TextButton(
                      onPressed: onCancelSelection,
                      child: const Text('Cancel'),
                    ),
                    IconButton(
                      tooltip: 'Download selected',
                      icon: const Icon(Icons.download_outlined, color: Color(0xFF38BDF8)),
                      onPressed: selectedPhotoIds.isEmpty ? null : onDownloadSelected,
                    ),
                    FilledButton.icon(
                      style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
                      onPressed: selectedPhotoIds.isEmpty ? null : onDeleteSelected,
                      icon: const Icon(Icons.delete_outline, size: 16),
                      label: const Text('Delete'),
                    ),
                  ],
                )
              : Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.arrow_back, size: 20),
                      onPressed: onBack,
                    ),
                    Text('Gallery • $photoTotal items', style: TextStyle(fontSize: 13, color: mutedFg)),
                    const Spacer(),
                    if (photoItems.isNotEmpty)
                      TextButton(
                        onPressed: onEnterSelection,
                        child: const Text('Select'),
                      ),
                    FilledButton.icon(
                      onPressed: onSync,
                      icon: const Icon(Icons.add, size: 16),
                      label: const Text('Sync'),
                    ),
                  ],
                ),
        ),
        Expanded(
          child: appLoading
              ? const Center(child: CircularProgressIndicator())
              : photoGroups.isEmpty
                  ? Center(child: Text('No items in Gallery yet. Tap Sync.', style: TextStyle(color: mutedFg)))
                  : RefreshIndicator(
                      onRefresh: onRefresh,
                      child: ListView.builder(
                        controller: scrollController,
                        padding: const EdgeInsets.fromLTRB(18, 6, 18, 24),
                        itemCount: photoGroups.length,
                        itemBuilder: (ctx, gi) {
                          final grp = photoGroups[gi] as Map<String, dynamic>;
                          final items = grp['items'] as List<dynamic>;
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Padding(
                                padding: const EdgeInsets.symmetric(vertical: 4),
                                child: Row(
                                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                  children: [
                                    Text(grp['date'] as String, style: TextStyle(fontSize: 12, color: mutedFg)),
                                    Text('${items.length}', style: TextStyle(fontSize: 12, color: mutedFg)),
                                  ],
                                ),
                              ),
                              GridView.builder(
                                padding: EdgeInsets.zero,
                                shrinkWrap: true,
                                physics: const NeverScrollableScrollPhysics(),
                                itemCount: items.length,
                                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                                  crossAxisCount: MediaQuery.sizeOf(context).width >= 1050
                                      ? 7
                                      : (MediaQuery.sizeOf(context).width >= 720 ? 5 : 3),
                                  mainAxisSpacing: 2,
                                  crossAxisSpacing: 2,
                                ),
                                itemBuilder: (_, idx) {
                                  final item = items[idx] as Map<String, dynamic>;
                                  final pid = item['id'] as int;
                                  final isVideo = item['media_type'] == 'video';
                                  final isSelected = selectedPhotoIds.contains(pid);
                                  final globalIdx = photoItems.indexWhere((p) => p['id'] == pid);
                                  return GestureDetector(
                                    onLongPress: () => onToggleSelect(pid),
                                    onTap: () {
                                      if (selectingPhotos) {
                                        onToggleSelect(pid);
                                      } else {
                                        _openPhotoViewer(context, globalIdx >= 0 ? globalIdx : 0);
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
                                            Image.network(
                                              api.photoThumbUrl(pid),
                                              fit: BoxFit.cover,
                                              loadingBuilder: (_, child, progress) =>
                                                  progress == null ? child : Container(color: mutedBg),
                                              errorBuilder: (_, _, _) => Container(
                                                color: mutedBg,
                                                child: Icon(
                                                  isVideo ? Icons.videocam_outlined : Icons.broken_image_outlined,
                                                  size: 22,
                                                  color: Colors.white38,
                                                ),
                                              ),
                                            ),
                                            if (isVideo)
                                              const Positioned(
                                                bottom: 5,
                                                right: 5,
                                                child: Icon(Icons.play_circle_filled, size: 20, color: Colors.white),
                                              ),
                                            if (selectingPhotos)
                                              Positioned(
                                                top: 6,
                                                right: 6,
                                                child: Container(
                                                  width: 22,
                                                  height: 22,
                                                  decoration: BoxDecoration(
                                                    shape: BoxShape.circle,
                                                    color: isSelected
                                                        ? const Color(0xFF38BDF8)
                                                        : Colors.black45,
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
                              ),
                            ],
                          );
                        },
                      ),
                    ),
        ),
      ],
    );
  }

  void _openPhotoViewer(BuildContext context, int initialIndex) {
    int currentIdx = initialIndex;
    final pageCtrl = PageController(initialPage: initialIndex);

    Navigator.of(context).push(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setViewerState) => Scaffold(
            backgroundColor: Colors.black,
            appBar: AppBar(
              backgroundColor: Colors.black,
              foregroundColor: Colors.white,
              title: Text(
                photoItems.isNotEmpty && currentIdx < photoItems.length
                    ? (photoItems[currentIdx]['taken_at'] as String? ?? '')
                    : '',
                style: const TextStyle(fontSize: 13, color: Colors.white70),
              ),
              actions: [
                IconButton(
                  icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
                  onPressed: () async {
                    if (photoItems.isEmpty || currentIdx >= photoItems.length) return;
                    final item = photoItems[currentIdx] as Map<String, dynamic>;
                    final ok = await showDialog<bool>(
                      context: ctx,
                      builder: (d) => AlertDialog(
                        title: const Text('Delete Photo'),
                        content: Text('Delete "${item['filename']}" permanently?'),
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
                    await api.deletePhoto(item['id'] as int);
                    await onAfterSingleDelete();
                    if (!ctx.mounted) return;
                    if (photoItems.isEmpty) {
                      Navigator.pop(ctx);
                    } else {
                      setViewerState(() {
                        if (currentIdx >= photoItems.length) {
                          currentIdx = photoItems.length - 1;
                        }
                      });
                    }
                  },
                ),
              ],
            ),
            body: PageView.builder(
              controller: pageCtrl,
              itemCount: photoItems.length,
              onPageChanged: (i) => setViewerState(() => currentIdx = i),
              itemBuilder: (_, idx) {
                final item = photoItems[idx] as Map<String, dynamic>;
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
                                    child: Image.network(
                                      api.photoThumbUrl(item['id'] as int),
                                      fit: BoxFit.cover,
                                      loadingBuilder: (_, child, progress) => progress == null
                                          ? child
                                          : Container(
                                              color: const Color(0xFF1E293B),
                                              child: const Center(child: CircularProgressIndicator()),
                                            ),
                                      errorBuilder: (_, _, _) => Container(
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
                    child: Image.network(
                      api.photoFullUrl(item['id'] as int),
                      fit: BoxFit.contain,
                      loadingBuilder: (_, child, progress) =>
                          progress == null ? child : const CircularProgressIndicator(),
                      errorBuilder: (_, _, _) => const Icon(Icons.broken_image, color: Colors.white54, size: 48),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
