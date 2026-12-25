import 'package:flutter/material.dart';
import '../core/models.dart';
import '../services/api_client.dart';
import '../services/audio_controller.dart';
import 'books_screen.dart';
import 'documents_screen.dart';
import 'downloader_screen.dart';

class AppsScreen extends StatelessWidget {
  final CloudApiClient api;
  final AudioController audio;
  final String? currentDrive;
  final Color mutedBg;
  final VoidCallback onBack;
  final VoidCallback onOpenGallery;
  final VoidCallback onOpenMedia;
  final VoidCallback onOpenFiles;
  final VoidCallback onOpenMusic;
  final VoidCallback onSync;
  final VoidCallback onUpload;
  final VoidCallback onScanPhone;

  const AppsScreen({
    super.key,
    required this.api,
    required this.audio,
    required this.currentDrive,
    required this.mutedBg,
    required this.onBack,
    required this.onOpenGallery,
    required this.onOpenMedia,
    required this.onOpenFiles,
    required this.onOpenMusic,
    required this.onSync,
    required this.onUpload,
    required this.onScanPhone,
  });

  @override
  Widget build(BuildContext context) {
    final items = <AppGridItem>[
      AppGridItem(
        label: 'Gallery',
        icon: Icons.photo_library_outlined,
        color: const Color(0xFF38BDF8),
        onTap: onOpenGallery,
      ),
      AppGridItem(
        label: 'Media',
        icon: Icons.movie_outlined,
        color: const Color(0xFFF43F5E),
        onTap: onOpenMedia,
      ),
      AppGridItem(
        label: 'Files',
        icon: Icons.folder_outlined,
        color: const Color(0xFFF59E0B),
        onTap: onOpenFiles,
      ),
      AppGridItem(
        label: 'Music',
        icon: Icons.music_note_outlined,
        color: const Color(0xFF4ADE80),
        onTap: onOpenMusic,
      ),
      AppGridItem(
        label: 'Books',
        icon: Icons.menu_book_outlined,
        color: const Color(0xFF8B5CF6),
        onTap: () {
          Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => BooksScreen(api: api, audio: audio, activeDrive: currentDrive),
            ),
          );
        },
      ),
      AppGridItem(
        label: 'Documents',
        icon: Icons.folder_special_outlined,
        color: const Color(0xFFA78BFA),
        onTap: () {
          Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => DocumentsScreen(api: api, activeDrive: currentDrive),
            ),
          );
        },
      ),
      AppGridItem(
        label: 'Sync',
        icon: Icons.sync_outlined,
        color: const Color(0xFFA855F7),
        onTap: onSync,
      ),
      AppGridItem(
        label: 'Upload',
        icon: Icons.upload_file_outlined,
        color: const Color(0xFF06B6D4),
        onTap: onUpload,
      ),
      AppGridItem(
        label: 'Download',
        icon: Icons.download_for_offline_outlined,
        color: const Color(0xFFEF4444),
        onTap: () {
          Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => DownloaderScreen(api: api)),
          );
        },
      ),
      AppGridItem(
        label: 'Scan Photos & Videos',
        icon: Icons.perm_media_outlined,
        color: const Color(0xFF2DD4BF),
        onTap: onScanPhone,
      ),
    ];

    return Column(
      key: const ValueKey('apps'),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 4, 18, 8),
          child: Row(
            children: [
              IconButton(
                icon: const Icon(Icons.arrow_back),
                onPressed: onBack,
              ),
              const Text('Apps', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
            ],
          ),
        ),
        Expanded(
          child: GridView.builder(
            padding: const EdgeInsets.fromLTRB(18, 6, 18, 24),
            itemCount: items.length,
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: MediaQuery.sizeOf(context).width >= 900 ? 4 : 2,
              mainAxisSpacing: 12,
              crossAxisSpacing: 12,
              childAspectRatio: MediaQuery.sizeOf(context).width >= 900 ? 1.55 : 1.35,
            ),
            itemBuilder: (_, idx) {
              final it = items[idx];
              return InkWell(
                onTap: it.onTap,
                borderRadius: BorderRadius.circular(20),
                child: Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: mutedBg,
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: Colors.white10),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: it.color.withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(it.icon, color: it.color, size: 22),
                      ),
                      Text(
                        it.label,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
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
}
