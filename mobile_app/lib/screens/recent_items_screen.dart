import 'package:flutter/material.dart';
import '../services/api_client.dart';
import '../widgets/auth_network_image.dart';
import '../services/audio_controller.dart';
import 'books_screen.dart';
import 'videos_screen.dart';

class RecentItemsScreen extends StatefulWidget {
  final CloudApiClient api;
  final AudioController audio;
  final void Function(int photoId, String? drive) onOpenPhoto;

  const RecentItemsScreen({
    super.key,
    required this.api,
    required this.audio,
    required this.onOpenPhoto,
  });

  @override
  State<RecentItemsScreen> createState() => _RecentItemsScreenState();
}

class _RecentItemsScreenState extends State<RecentItemsScreen> {
  bool _loading = true;
  List<dynamic> _items = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final items = await widget.api.getDashboardRecent(limit: 60);
      if (mounted) {
        setState(() {
          _items = items;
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
      appBar: AppBar(title: const Text('Recently Added')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _items.isEmpty
              ? const Center(child: Text('No recent items found'))
              : GridView.builder(
                  padding: const EdgeInsets.all(14),
                  itemCount: _items.length,
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: MediaQuery.sizeOf(context).width >= 900 ? 5 : 3,
                    mainAxisSpacing: 10,
                    crossAxisSpacing: 10,
                    childAspectRatio: 0.82,
                  ),
                  itemBuilder: (_, idx) {
                    final r = _items[idx] as Map<String, dynamic>;
                    final kind = (r['kind'] as String?) ?? '';
                    final id = (r['id'] as int?) ?? 0;
                    final videoId = (r['video_id'] as num?)?.toInt();
                    final mediaId = (r['media_id'] as num?)?.toInt();
                    final rawThumb = (r['thumbnail_url'] as String?) ?? '';
                    final thumbUrl = rawThumb.isNotEmpty
                        ? widget.api.resolveApiUrl(rawThumb)
                        : kind == 'music'
                            ? widget.api.musicCoverUrl(id)
                            : kind == 'video'
                                ? (videoId != null ? widget.api.videoThumbnailUrl(videoId) : widget.api.photoThumbUrl(mediaId ?? id))
                                : kind == 'book'
                                    ? widget.api.bookCoverUrl(id)
                                    : widget.api.photoThumbUrl(mediaId ?? id);
                    final knownFailed = widget.api.failedThumbUrls.contains(thumbUrl);
                    return GestureDetector(
                      onTap: () {
                        if (kind == 'music') {
                          widget.audio.playFromQueue(r, [r]);
                        } else if (kind == 'video') {
                          if (videoId != null) {
                            Navigator.of(context).push(
                              MaterialPageRoute(builder: (_) => VideoDetailScreen(api: widget.api, videoId: videoId)),
                            );
                          } else if (mediaId != null) {
                            Navigator.pop(context);
                            widget.onOpenPhoto(mediaId, r['drive'] as String?);
                          } else if (r['source'] == 'videos') {
                            Navigator.of(context).push(
                              MaterialPageRoute(builder: (_) => VideoDetailScreen(api: widget.api, videoId: id)),
                            );
                          } else {
                            Navigator.pop(context);
                            widget.onOpenPhoto(id, r['drive'] as String?);
                          }
                        } else if (kind == 'book') {
                          Navigator.of(context).push(
                            MaterialPageRoute(builder: (_) => BookDetailScreen(api: widget.api, bookId: id)),
                          );
                        } else {
                          Navigator.pop(context);
                          widget.onOpenPhoto(mediaId ?? id, r['drive'] as String?);
                        }
                      },
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(12),
                              child: knownFailed
                                  ? Container(
                                      color: const Color(0xFF18181B),
                                      child: const Center(child: Icon(Icons.insert_drive_file_outlined, color: Colors.white38)),
                                    )
                                  : AuthNetworkImage(
                                      url: thumbUrl,
                                      api: widget.api,
                                      width: double.infinity,
                                      fit: BoxFit.cover,
                                      errorWidget: (_, _, _) {
                                        widget.api.failedThumbUrls.add(thumbUrl);
                                        return Container(
                                          color: const Color(0xFF18181B),
                                          child: const Center(child: Icon(Icons.insert_drive_file_outlined, color: Colors.white38)),
                                        );
                                      },
                                    ),
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            r['title'] as String? ?? '',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
                          ),
                        ],
                      ),
                    );
                  },
                ),
    );
  }
}
