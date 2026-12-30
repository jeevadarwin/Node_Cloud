import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;

import '../core/app_theme.dart';
import '../core/models.dart';
import '../services/api_client.dart';
import '../services/endpoint_manager.dart';
import '../services/audio_controller.dart';
import '../services/transfer_queue.dart';
import '../widgets/auth_network_image.dart';
import '../widgets/cloud_menu.dart';
import '../widgets/cloud_app_icon.dart';
import '../widgets/dashboard_customize_sheet.dart';
import '../widgets/drive_cards.dart';
import '../widgets/skeleton_loaders.dart';
import '../widgets/sync_loaders.dart';
import 'books_screen.dart';
import 'documents_screen.dart';
import 'downloader_screen.dart';
import 'duplicates_screen.dart';
import 'recent_items_screen.dart';
import 'storage_health_screen.dart';
import 'storage_details_screen.dart';
import 'transfers_screen.dart';
import 'trash_screen.dart';
import 'videos_screen.dart';

class HomeScreen extends StatefulWidget {
  final CloudApiClient api;
  final AudioController audio;
  final TransferQueueService transferQueue;
  final List<dynamic> drives;
  final Map<String, dynamic>? activeDrive;
  final Map<String, dynamic> dashboard;
  final Map<String, dynamic> storageHealth;
  final List<dynamic> activeDownloadJobs;
  final bool loading;
  final bool authError;
  final String? error;
  final bool cardsExpanded;
  final int carouselIndex;
  final bool syncing;
  final int syncCurrent;
  final int syncTotal;
  final String syncLabel;
  final int syncBytesDone;
  final int syncBytesTotal;
  final Color mutedBg;
  final Color mutedFg;
  final Future<void> Function() onRefresh;
  final VoidCallback onOpenServerDialog;
  final VoidCallback onOpenSearch;
  final VoidCallback onOpenSettings;
  final VoidCallback onOpenGallery;
  final void Function(int photoId, String? drive) onOpenPhoto;
  final VoidCallback onOpenMusic;
  final VoidCallback onOpenVideos;
  final VoidCallback onOpenFiles;
  final VoidCallback onSync;
  final VoidCallback onUpload;
  final VoidCallback onScanPhone;
  final VoidCallback onExpandCards;
  final ValueChanged<int> onCarouselPageChanged;
  final ValueChanged<String> onSelectDrive;
  final void Function(int idx) onLongPressDrive;
  final ValueChanged<String> onShowSnack;
  final VoidCallback onCancelSync;

  const HomeScreen({
    super.key,
    required this.api,
    required this.audio,
    required this.transferQueue,
    required this.drives,
    required this.activeDrive,
    required this.dashboard,
    required this.storageHealth,
    required this.activeDownloadJobs,
    required this.loading,
    required this.authError,
    required this.error,
    required this.cardsExpanded,
    required this.carouselIndex,
    required this.syncing,
    required this.syncCurrent,
    required this.syncTotal,
    required this.syncLabel,
    required this.syncBytesDone,
    required this.syncBytesTotal,
    required this.mutedBg,
    required this.mutedFg,
    required this.onRefresh,
    required this.onOpenServerDialog,
    required this.onOpenSearch,
    required this.onOpenSettings,
    required this.onOpenGallery,
    required this.onOpenPhoto,
    required this.onOpenMusic,
    required this.onOpenVideos,
    required this.onOpenFiles,
    required this.onSync,
    required this.onUpload,
    required this.onScanPhone,
    required this.onExpandCards,
    required this.onCarouselPageChanged,
    required this.onSelectDrive,
    required this.onLongPressDrive,
    required this.onShowSnack,
    required this.onCancelSync,
  });

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  bool _showScrollSearch = false;
  bool _showApps = false;
  DashboardConfig _dashConfig = DashboardConfig();

  @override
  void initState() {
    super.initState();
    _loadDashConfig();
  }

  Future<void> _loadDashConfig() async {
    final cfg = await DashboardConfig.load();
    if (mounted) setState(() => _dashConfig = cfg);
  }

  Future<void> _openCustomizeSheet() async {
    final updated = await showDashboardCustomizeSheet(context, _dashConfig);
    if (updated != null && mounted) {
      await updated.save();
      setState(() => _dashConfig = updated);
    }
  }

  bool _menuOpen = false;

  Future<void> _openMenu(bool connected) async {
    if (_menuOpen) return;
    setState(() => _menuOpen = true);
    await showCloudMenu(
      context,
      connected: connected,
      onConnection: widget.onOpenServerDialog,
      entries: [
        CloudMenuEntry('Profile', _openProfile),
        CloudMenuEntry('Settings', widget.onOpenSettings),
        CloudMenuEntry('About', _openAbout),
        if (!widget.api.isUploadOnly)
          CloudMenuEntry('Customize dashboard', _openCustomizeSheet),
      ],
    );
    if (mounted) setState(() => _menuOpen = false);
  }

  void _openProfile() {
    final api = widget.api;
    showCloudInfo(
      context,
      title: 'Profile',
      children: [
        Center(
          child: CircleAvatar(
            radius: 34,
            backgroundColor: _parseAvatarColor(api.avatarColor),
            child: Text(
              api.profileName.isEmpty ? 'O' : api.profileName[0].toUpperCase(),
              style: const TextStyle(fontSize: 26, color: Colors.white),
            ),
          ),
        ),
        const SizedBox(height: 16),
        Center(
          child: Text(
            api.profileName,
            style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
          ),
        ),
        const SizedBox(height: 24),
        ListTile(
          leading: const Icon(Icons.badge_outlined),
          title: const Text('Profile'),
          subtitle: Text(
            api.isOwner
                ? 'Owner • Shared media & personal activity'
                : 'Shared media & personal activity',
          ),
        ),
        if (api.deviceName.isNotEmpty)
          ListTile(
            leading: const Icon(Icons.devices_outlined),
            title: const Text('Device'),
            subtitle: Text(api.deviceName),
          ),
      ],
    );
  }

  void _openAbout() {
    showCloudInfo(
      context,
      title: 'About',
      children: const [
        Icon(Icons.cloud_outlined, size: 48),
        SizedBox(height: 16),
        Text(
          'Node Cloud',
          style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800),
        ),
        SizedBox(height: 8),
        Text(
          'Your personal cloud for keeping photos, videos, music, books and files together. Connect to your server to browse your library, play media and sync files across devices.',
        ),
        SizedBox(height: 20),
        Text('Version 1.0.0', style: TextStyle(fontWeight: FontWeight.w600)),
        SizedBox(height: 8),
        Text('Manage your connection and device preferences in Settings.'),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 380),
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      transitionBuilder: (child, anim) {
        return AnimatedBuilder(
          animation: anim,
          builder: (_, _) {
            final blur = (1.0 - anim.value) * 10.0;
            return ImageFiltered(
              imageFilter: ImageFilter.blur(sigmaX: blur, sigmaY: blur),
              child: FadeTransition(
                opacity: anim,
                child: ScaleTransition(
                  scale: Tween<double>(begin: 0.96, end: 1.0).animate(anim),
                  child: child,
                ),
              ),
            );
          },
        );
      },
      child: widget.cardsExpanded
          ? DriveCarousel(
              drives: widget.drives,
              carouselIndex: widget.carouselIndex,
              onPageChanged: widget.onCarouselPageChanged,
              onSelectDrive: widget.onSelectDrive,
              mutedBg: widget.mutedBg,
              mutedFg: widget.mutedFg,
            )
          : (widget.loading && widget.drives.isEmpty && widget.dashboard.isEmpty
                ? const HomeDashboardSkeleton()
                : _buildHomeContent(context)),
    );
  }

  String _fmtCap(num gb) {
    if (gb >= 1000) return '${(gb / 1024).toStringAsFixed(2)} TB';
    return '${gb.toStringAsFixed(1)} GB';
  }

  Color _parseAvatarColor(String hex) {
    final cleaned = hex.replaceAll('#', '').trim();
    if (cleaned.length == 6) {
      final val = int.tryParse('FF$cleaned', radix: 16);
      if (val != null) return Color(val);
    }
    return const Color(0xFF4F46E5);
  }

  Widget _buildHomeContent(BuildContext context) {
    final summary =
        (widget.dashboard['storage_summary'] as Map<String, dynamic>?) ?? {};
    final breakdown = (summary['breakdown'] as Map<String, dynamic>?) ?? {};
    final continueWatching =
        (widget.dashboard['continue_watching'] as List<dynamic>?) ?? [];
    final recentlyAdded =
        (widget.dashboard['recently_added'] as List<dynamic>?) ?? [];

    final onlineDrives = widget.drives
        .where((d) => d['available'] == true)
        .toList();
    final totalFreeGb =
        (summary['free_gb'] as num?)?.toDouble() ??
        onlineDrives.fold<double>(
          0.0,
          (sum, d) => sum + ((d['free_gb'] as num?)?.toDouble() ?? 0.0),
        );
    final totalGb =
        (summary['total_gb'] as num?)?.toDouble() ??
        onlineDrives.fold<double>(
          0.0,
          (sum, d) => sum + ((d['total_gb'] as num?)?.toDouble() ?? 0.0),
        );
    final usedPct =
        (summary['used_percent'] as num?)?.toDouble() ??
        (totalGb > 0 ? ((totalGb - totalFreeGb) / totalGb * 100) : 0.0);

    final isConnected =
        !widget.authError && widget.error == null && widget.drives.isNotEmpty;
    final photosB = (breakdown['photos'] as num?)?.toInt() ?? 0;
    final videosB = (breakdown['videos'] as num?)?.toInt() ?? 0;
    final musicB = (breakdown['music'] as num?)?.toInt() ?? 0;
    final booksB = (breakdown['books'] as num?)?.toInt() ?? 0;
    final otherB = (breakdown['other'] as num?)?.toInt() ?? 0;

    final continueItems =
        (widget.dashboard['continue_items'] as List<dynamic>?) ??
        continueWatching
            .map(
              (v) => {
                'type': 'video',
                'id': v['id'],
                'title': v['title'],
                'progress_pct': ((v['duration'] as num?) ?? 0) > 0
                    ? (((v['resume_position_seconds'] as num?) ?? 0) /
                          ((v['duration'] as num?) ?? 1) *
                          100)
                    : 0.0,
              },
            )
            .toList();

    final sectionBuilders = <String, Widget Function()>{
      'storage': () => _buildStorageSection(
        onlineDrivesCount: onlineDrives.length,
        totalDrivesCount: widget.drives.length,
        totalFreeGb: totalFreeGb,
        usedPct: usedPct,
        photosB: photosB,
        videosB: videosB,
        musicB: musicB,
        booksB: booksB,
        otherB: otherB,
      ),
      'drives': () => _buildDrivesSection(onlineDrives.length),
      'quick_access': () => _buildQuickAccessSection(context),
      'continue': () => _buildContinueSection(context, continueItems),
      'recently_added': () =>
          _buildRecentlyAddedSection(context, recentlyAdded),
      'transfers': () => _buildTransfersSection(),
    };

    return RefreshIndicator(
      key: const ValueKey('home'),
      onRefresh: widget.onRefresh,
      child: NotificationListener<UserScrollNotification>(
        onNotification: (notification) {
          if (notification.depth != 0 ||
              notification.metrics.axis != Axis.vertical) {
            return false;
          }
          final show =
              notification.metrics.pixels > 0 &&
              notification.direction == ScrollDirection.forward;
          if (notification.direction != ScrollDirection.idle &&
              show != _showScrollSearch) {
            setState(() => _showScrollSearch = show);
          }
          return false;
        },
        child: ListView(
          padding: const EdgeInsets.fromLTRB(18, 6, 18, 28),
          children: [
            // 1. Header
            Row(
              children: [
                const Text(
                  'Node Cloud',
                  style: TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.4,
                  ),
                ),
                const SizedBox(width: 10),
                ListenableBuilder(
                  listenable: widget.api.endpointManager,
                  builder: (context, _) {
                    final em = widget.api.endpointManager;
                    final String label;
                    final Color dotColor;
                    if (em.isSwitching) {
                      label = 'Switching...';
                      dotColor = const Color(0xFFF59E0B);
                    } else {
                      switch (em.routeMode) {
                        case RouteMode.lan:
                          final ms = em.lastLatencyMs;
                          label = ms != null ? 'LAN · ${ms}ms' : 'LAN';
                          dotColor = const Color(0xFF22C55E);
                        case RouteMode.online:
                          final ms = em.lastLatencyMs;
                          label = em.tailcatLocalPort != null
                              ? (ms != null ? 'Tailcat · ${ms}ms' : 'Tailcat')
                              : (ms != null ? 'Online · ${ms}ms' : 'Online');
                          dotColor = const Color(0xFF06B6D4);
                        case RouteMode.offline:
                          label = 'Offline';
                          dotColor = const Color(0xFFEF4444);
                      }
                    }
                    return Tooltip(
                      message: 'Tap to test & switch route',
                      child: InkWell(
                        borderRadius: BorderRadius.circular(999),
                        onTap: () => em.refreshRoute(force: true),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: dotColor.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: dotColor.withValues(alpha: 0.35),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 7,
                                height: 7,
                                decoration: BoxDecoration(
                                  color: dotColor,
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                label,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                  color: dotColor,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
                const Spacer(),
                TextButton(
                  style: TextButton.styleFrom(
                    backgroundColor: Theme.of(context).colorScheme.onSurface,
                    foregroundColor: Theme.of(context).colorScheme.surface,
                    shape: const StadiumBorder(),
                    minimumSize: const Size(82, 34),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                  ),
                  onPressed: () => _openMenu(isConnected),
                  child: CloudMenuToggleContent(open: _menuOpen),
                ),
              ],
            ),
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 220),
              reverseDuration: const Duration(milliseconds: 160),
              transitionBuilder: (child, animation) => FadeTransition(
                opacity: animation,
                child: SlideTransition(
                  position:
                      Tween<Offset>(
                        begin: const Offset(0, -0.15),
                        end: Offset.zero,
                      ).animate(
                        CurvedAnimation(
                          parent: animation,
                          curve: Curves.easeOutCubic,
                        ),
                      ),
                  child: child,
                ),
              ),
              child: !widget.api.isUploadOnly && _showScrollSearch
                  ? Padding(
                      key: const ValueKey('search_visible'),
                      padding: const EdgeInsets.only(top: 10),
                      child: InkWell(
                        onTap: widget.onOpenSearch,
                        borderRadius: BorderRadius.circular(14),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 11,
                          ),
                          decoration: BoxDecoration(
                            color: widget.mutedBg,
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: Colors.white10),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                Icons.search_rounded,
                                size: 19,
                                color: widget.mutedFg,
                              ),
                              const SizedBox(width: 10),
                              Text(
                                'Search everything...',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: widget.mutedFg,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    )
                  : const SizedBox.shrink(key: ValueKey('search_hidden')),
            ),
            const SizedBox(height: 14),

            if (widget.api.isUploadOnly) ...[
              _buildStorageSection(
                onlineDrivesCount: onlineDrives.length,
                totalDrivesCount: widget.drives.length,
                totalFreeGb: totalFreeGb,
                usedPct: usedPct,
                photosB: photosB,
                videosB: videosB,
                musicB: musicB,
                booksB: booksB,
                otherB: otherB,
              ),
              const SizedBox(height: 16),
              _buildDrivesSection(onlineDrives.length),
              const SizedBox(height: 16),
              _buildUploadOnlyCard(),
              _buildTransfersSection(),
            ] else ...[
              for (final secId in _dashConfig.sectionOrder)
                if (!_dashConfig.hiddenSections.contains(secId))
                  sectionBuilders[secId]?.call() ?? const SizedBox.shrink(),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildUploadOnlyCard() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: widget.mutedBg,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: AppColors.accent.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.upload_rounded, color: AppColors.accent),
              SizedBox(width: 8),
              Text(
                'Upload-Only Device',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'This device is paired with upload-only permissions. You can upload files and sync photos/videos, while browsing and deletion are disabled.',
            style: TextStyle(fontSize: 12, color: widget.mutedFg),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: widget.onUpload,
                  icon: const Icon(Icons.upload_file_outlined, size: 18),
                  label: const Text('Upload Files'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: widget.onSync,
                  icon: const Icon(Icons.sync_outlined, size: 18),
                  label: const Text('Sync Media'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildStorageSection({
    required int onlineDrivesCount,
    required int totalDrivesCount,
    required double totalFreeGb,
    required double usedPct,
    required int photosB,
    required int videosB,
    required int musicB,
    required int booksB,
    required int otherB,
  }) {
    final capacity =
        (widget.dashboard['storage_summary']?['total_gb'] as num?)
            ?.toDouble() ??
        widget.drives
            .where((d) => d['available'] == true)
            .fold<double>(
              0,
              (sum, d) => sum + ((d['total_gb'] as num?)?.toDouble() ?? 0),
            );
    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: onlineDrivesCount == 0 || widget.api.isUploadOnly
            ? null
            : () {
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => StorageDetailsScreen(
                      api: widget.api,
                      volumes:
                          (widget.dashboard['storage_summary']?['physical_volumes']
                              as List<dynamic>?) ??
                          [],
                      capacity: capacity,
                      free: totalFreeGb,
                      breakdown: {
                        'photos': photosB,
                        'videos': videosB,
                        'music': musicB,
                        'books': booksB,
                        'other': otherB,
                      },
                    ),
                  ),
                );
              },
        child: Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: widget.mutedBg,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: Colors.white10),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Storage',
                      style: TextStyle(fontSize: 14, color: widget.mutedFg),
                    ),
                  ),
                  Text(
                    onlineDrivesCount > 0
                        ? '${usedPct.toStringAsFixed(0)}% used'
                        : 'Offline',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  if (!widget.api.isUploadOnly)
                    const Icon(Icons.chevron_right, size: 18),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                onlineDrivesCount > 0
                    ? '${_fmtCap(totalFreeGb)} free'
                    : '-- free',
                style: const TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (onlineDrivesCount > 0)
                Text(
                  '${(capacity - totalFreeGb).clamp(0.0, capacity).toStringAsFixed(1)} GB used of ${capacity.toStringAsFixed(1)} GB',
                  style: TextStyle(fontSize: 13, color: widget.mutedFg),
                ),
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(999),
                child: LinearProgressIndicator(
                  value: (usedPct / 100).clamp(0.0, 1.0),
                  minHeight: 7,
                  backgroundColor: Colors.white10,
                  valueColor: const AlwaysStoppedAnimation(AppColors.accent),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDrivesSection(int onlineCount) {
    final isCompact = _dashConfig.driveLayout == 'compact';
    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                'DRIVES ($onlineCount/${widget.drives.length} ONLINE)',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: widget.mutedFg,
                  letterSpacing: 1.0,
                ),
              ),
              const Spacer(),
              IconButton(
                tooltip: 'Open expanded drive view',
                iconSize: 18,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                icon: Icon(
                  isCompact
                      ? Icons.credit_card_outlined
                      : Icons.view_agenda_outlined,
                  color: widget.mutedFg,
                ),
                onPressed: widget.drives.isEmpty ? null : widget.onExpandCards,
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (isCompact)
            SizedBox(
              height: 44,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: widget.drives.length,
                separatorBuilder: (_, _) => const SizedBox(width: 8),
                itemBuilder: (_, idx) {
                  final d = widget.drives[idx] as Map<String, dynamic>;
                  final isAvail = d['available'] == true;
                  final isActive =
                      isAvail && d['drive'] == widget.activeDrive?['drive'];
                  final driveName = d['drive']?.toString() ?? 'Drive';
                  return ActionChip(
                    avatar: Icon(
                      Icons.circle,
                      size: 10,
                      color: isAvail ? AppColors.green : Colors.redAccent,
                    ),
                    backgroundColor: isActive
                        ? AppColors.accent.withValues(alpha: 0.16)
                        : widget.mutedBg,
                    side: BorderSide(
                      color: isActive
                          ? AppColors.accent.withValues(alpha: 0.6)
                          : Colors.white12,
                    ),
                    label: Text(
                      isAvail
                          ? '$driveName · ${d['free_gb']} GB'
                          : '$driveName · Offline',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: isActive
                            ? FontWeight.w700
                            : FontWeight.w500,
                      ),
                    ),
                    onPressed: () {
                      if (!isAvail) {
                        widget.onShowSnack('$driveName is disconnected');
                        return;
                      }
                      widget.onSelectDrive(driveName);
                    },
                  );
                },
              ),
            )
          else
            SizedBox(
              height: 182,
              child: widget.drives.isEmpty
                  ? const Center(
                      child: WalletCardWidget(
                        isDark: true,
                        isOffline: true,
                        title: 'No drives loaded',
                        badge: 'Offline',
                      ),
                    )
                  : ListView.separated(
                      scrollDirection: Axis.horizontal,
                      itemCount: widget.drives.length,
                      separatorBuilder: (_, _) => const SizedBox(width: 12),
                      itemBuilder: (_, idx) {
                        final d = widget.drives[idx] as Map<String, dynamic>;
                        final isAvail = d['available'] == true;
                        final isActive =
                            isAvail &&
                            d['drive'] == widget.activeDrive?['drive'];
                        final driveName = d['drive']?.toString() ?? 'Drive';
                        final healthDrives =
                            (widget.storageHealth['drives']
                                as List<dynamic>?) ??
                            [];
                        final hEntry = healthDrives
                            .cast<Map<String, dynamic>?>()
                            .firstWhere(
                              (h) => h?['drive'] == driveName,
                              orElse: () => null,
                            );
                        String? healthLabel;
                        if (isAvail && hEntry != null) {
                          final cap =
                              hEntry['capacity_status'] as String? ?? 'ok';
                          final hs =
                              (hEntry['health_status'] as String? ?? 'Healthy')
                                  .toLowerCase();
                          if (cap == 'critical' || cap == 'warning') {
                            healthLabel = 'Low Space';
                          } else if (hs != 'healthy' && hs != 'unknown') {
                            healthLabel = 'Check Disk';
                          } else {
                            healthLabel = 'Healthy';
                          }
                        }
                        final tier = (d['speed_tier'] as String?) ?? 'lower';
                        final isCache = d['is_cache_drive'] == true;
                        final tierLabel = tier == 'fastest'
                            ? (isCache ? 'Fastest · Cache' : 'Fastest')
                            : 'Lower';
                        return GestureDetector(
                          onTap: () {
                            if (!isAvail) {
                              widget.onShowSnack('$driveName is disconnected');
                              return;
                            }
                            widget.onSelectDrive(driveName);
                          },
                          onLongPress: () => widget.onLongPressDrive(idx),
                          child: WalletCardWidget(
                            isDark: isActive || !isAvail,
                            isOffline: !isAvail,
                            title: isAvail
                                ? '$driveName • ${d['free_gb']} GB free'
                                : '$driveName • Disconnected',
                            badge: isActive
                                ? 'In use'
                                : (isAvail ? 'Online' : 'Offline'),
                            pathText: d['path'] as String?,
                            healthLabel: healthLabel,
                            tierLabel: tierLabel,
                          ),
                        );
                      },
                    ),
            ),
        ],
      ),
    );
  }

  Widget _buildQuickAccessSection(BuildContext context) {
    final driveName = widget.activeDrive?['drive'] as String?;
    final readOnly = widget.api.isReadOnly;
    final blockedOnReadOnly = {
      'downloader',
      'sync',
      'trash',
      'duplicates',
      'transfers',
    };
    final shortcutMap = {
      for (final o in DashboardConfig.allQuickAccessOptions) o.$1: o,
    };

    final tiles = _dashConfig.quickAccessIds
        .where((id) => !readOnly || !blockedOnReadOnly.contains(id))
        .map((id) => shortcutMap[id])
        .whereType<(String, String, IconData, Color)>()
        .toList();

    void handleShortcut(String id) {
      switch (id) {
        case 'gallery':
          widget.onOpenGallery();
          break;
        case 'music':
          widget.onOpenMusic();
          break;
        case 'videos':
          widget.onOpenVideos();
          break;
        case 'files':
          widget.onOpenFiles();
          break;
        case 'books':
          Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) =>
                  BooksScreen(api: widget.api, activeDrive: driveName),
            ),
          );
          break;
        case 'downloader':
          Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => DownloaderScreen(
                api: widget.api,
                onOpenMusic: widget.onOpenMusic,
              ),
            ),
          );
          break;
        case 'sync':
          widget.onSync();
          break;
        case 'trash':
          Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => TrashScreen(api: widget.api)),
          );
          break;
        case 'duplicates':
          Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => DuplicatesScreen(api: widget.api),
            ),
          );
          break;
        case 'health':
          Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => StorageHealthScreen(api: widget.api),
            ),
          );
          break;
        case 'transfers':
          Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => TransfersScreen(queue: widget.transferQueue),
            ),
          );
          break;
      }
    }

    final isWide = MediaQuery.sizeOf(context).width >= 840;
    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (tiles.isNotEmpty) ...[
            Text(
              'QUICK ACCESS',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: widget.mutedFg,
                letterSpacing: 1.0,
              ),
            ),
            const SizedBox(height: 10),
            GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: tiles.length,
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: isWide ? 6 : 4,
                mainAxisSpacing: 10,
                crossAxisSpacing: 8,
                childAspectRatio: isWide ? 1.15 : 0.95,
              ),
              itemBuilder: (_, idx) {
                final t = tiles[idx];
                return CloudAppIcon(
                  key: ValueKey(t.$1),
                  label: t.$2,
                  icon: t.$3,
                  compact: true,
                  index: idx,
                  onTap: () => handleShortcut(t.$1),
                );
              },
            ),
            const SizedBox(height: 12),
          ],
          InkWell(
            onTap: () => setState(() => _showApps = !_showApps),
            borderRadius: BorderRadius.circular(18),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              decoration: BoxDecoration(
                color: widget.mutedBg,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                  color: _showApps
                      ? Theme.of(context).colorScheme.onSurface
                            .withValues(alpha: 0.22)
                      : Colors.white10,
                ),
              ),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.onSurface
                          .withValues(alpha: 0.06),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(
                      Icons.apps_rounded,
                      color: Theme.of(context).colorScheme.onSurface,
                      size: 20,
                    ),
                  ),
                  const SizedBox(width: 12),
                  const Text(
                    'All Apps',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                  if (readOnly) ...[
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.amber.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: const Text(
                        'Read Only',
                        style: TextStyle(
                          fontSize: 10,
                          color: Colors.amber,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                  const Spacer(),
                  Icon(
                    _showApps
                        ? Icons.keyboard_arrow_up_rounded
                        : Icons.keyboard_arrow_down_rounded,
                    color: widget.mutedFg,
                  ),
                ],
              ),
            ),
          ),
          AnimatedSize(
            duration: const Duration(milliseconds: 260),
            curve: Curves.easeOutCubic,
            child: _showApps
                ? _buildAppsGrid(context)
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }

  Widget _buildContinueSection(
    BuildContext context,
    List<dynamic> continueItems,
  ) {
    if (continueItems.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'CONTINUE',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: widget.mutedFg,
              letterSpacing: 1.0,
            ),
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: 148,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: continueItems.length,
              separatorBuilder: (_, _) => const SizedBox(width: 10),
              itemBuilder: (_, idx) {
                final item = continueItems[idx] as Map<String, dynamic>;
                final type = (item['type'] as String?) ?? 'video';
                final id = (item['id'] as int?) ?? 0;
                final pct = (((item['progress_pct'] as num?) ?? 0) / 100.0)
                    .clamp(0.0, 1.0);
                final coverId = (item['cover_track_id'] as int?) ?? id;
                final imgUrl = type == 'book'
                    ? widget.api.bookCoverUrl(id)
                    : (type == 'playlist' || type == 'music')
                    ? widget.api.musicCoverUrl(coverId)
                    : widget.api.videoThumbnailUrl(id);
                final subText = type == 'book'
                    ? 'Page ${item['last_page'] ?? 0}/${item['page_count'] ?? 0}'
                    : (item['subtitle'] as String? ??
                          (type == 'video'
                              ? '${((pct * 100).round())}% watched'
                              : ''));

                return GestureDetector(
                  onTap: () {
                    if (type == 'video') {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) =>
                              VideoDetailScreen(api: widget.api, videoId: id),
                        ),
                      );
                    } else if (type == 'book') {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) =>
                              BookDetailScreen(api: widget.api, bookId: id),
                        ),
                      );
                    } else {
                      widget.onOpenMusic();
                    }
                  },
                  child: SizedBox(
                    width: 175,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(12),
                          child: SizedBox(
                            width: 175,
                            height: 102,
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                AuthNetworkImage(
                                  url: imgUrl,
                                  api: widget.api,
                                  fit: BoxFit.cover,
                                  errorWidget: (_, _, _) => Container(
                                    color: widget.mutedBg,
                                    child: Icon(
                                      type == 'book'
                                          ? Icons.menu_book_outlined
                                          : (type == 'music' ||
                                                type == 'playlist')
                                          ? Icons.music_note_outlined
                                          : Icons.movie_outlined,
                                      color: Colors.white38,
                                    ),
                                  ),
                                ),
                                if (type == 'video' || type == 'book')
                                  Positioned(
                                    left: 0,
                                    right: 0,
                                    bottom: 0,
                                    child: LinearProgressIndicator(
                                      value: pct,
                                      minHeight: 3,
                                      backgroundColor: Colors.white24,
                                      valueColor: AlwaysStoppedAnimation(
                                        type == 'book'
                                            ? const Color(0xFF8B5CF6)
                                            : const Color(0xFFE50914),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          item['title'] as String? ?? '',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (subText.isNotEmpty)
                          Text(
                            subText,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10,
                              color: widget.mutedFg,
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
    );
  }

  Widget _buildRecentlyAddedSection(
    BuildContext context,
    List<dynamic> recentlyAdded,
  ) {
    if (recentlyAdded.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                'RECENTLY ADDED',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: widget.mutedFg,
                  letterSpacing: 1.0,
                ),
              ),
              const Spacer(),
              GestureDetector(
                onTap: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => RecentItemsScreen(
                        api: widget.api,
                        audio: widget.audio,
                        onOpenPhoto: widget.onOpenPhoto,
                      ),
                    ),
                  );
                },
                child: const Text(
                  'See all',
                  style: TextStyle(
                    fontSize: 12,
                    color: AppColors.accent,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: 146,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: recentlyAdded.length,
              separatorBuilder: (_, _) => const SizedBox(width: 10),
              itemBuilder: (_, idx) {
                final r = recentlyAdded[idx] as Map<String, dynamic>;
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
                    ? (videoId != null
                          ? widget.api.videoThumbnailUrl(videoId)
                          : widget.api.photoThumbUrl(mediaId ?? id))
                    : kind == 'book'
                    ? widget.api.bookCoverUrl(id)
                    : widget.api.photoThumbUrl(mediaId ?? id);
                final knownFailed = widget.api.failedThumbUrls.contains(
                  thumbUrl,
                );
                return GestureDetector(
                  onTap: () {
                    if (kind == 'music') {
                      widget.audio.playFromQueue(r, [r]);
                    } else if (kind == 'video') {
                      if (videoId != null) {
                        Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => VideoDetailScreen(
                              api: widget.api,
                              videoId: videoId,
                            ),
                          ),
                        );
                      } else if (mediaId != null) {
                        widget.onOpenPhoto(mediaId, r['drive'] as String?);
                      } else if (r['source'] == 'videos') {
                        Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) =>
                                VideoDetailScreen(api: widget.api, videoId: id),
                          ),
                        );
                      } else {
                        widget.onOpenPhoto(id, r['drive'] as String?);
                      }
                    } else if (kind == 'book') {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) =>
                              BookDetailScreen(api: widget.api, bookId: id),
                        ),
                      );
                    } else {
                      widget.onOpenPhoto(mediaId ?? id, r['drive'] as String?);
                    }
                  },
                  child: SizedBox(
                    width: 114,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(12),
                          child: SizedBox(
                            width: 114,
                            height: 102,
                            child: knownFailed
                                ? Container(
                                    color: widget.mutedBg,
                                    child: Icon(
                                      Icons.insert_drive_file_outlined,
                                      color: widget.mutedFg,
                                    ),
                                  )
                                : AuthNetworkImage(
                                    url: thumbUrl,
                                    api: widget.api,
                                    fit: BoxFit.cover,
                                    placeholder: (_, _) =>
                                        Container(color: widget.mutedBg),
                                    errorWidget: (_, _, _) {
                                      widget.api.failedThumbUrls.add(thumbUrl);
                                      return Container(
                                        color: widget.mutedBg,
                                        child: Icon(
                                          Icons.insert_drive_file_outlined,
                                          color: widget.mutedFg,
                                        ),
                                      );
                                    },
                                  ),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          r['title'] as String? ?? '',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12,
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
      ),
    );
  }

  Widget _buildTransfersSection() {
    return Column(
      children: [
        ListenableBuilder(
          listenable: widget.transferQueue,
          builder: (ctx, _) {
            final qTasks = widget.transferQueue.activeTasks;
            if (qTasks.isEmpty) return const SizedBox.shrink();
            final totalB = widget.transferQueue.totalBytesAll;
            final sentB = widget.transferQueue.sentBytesAll;
            final pct = totalB > 0 ? (sentB / totalB).clamp(0.0, 1.0) : 0.0;
            final speedStr = widget.transferQueue.formattedSpeed;
            final etaStr = widget.transferQueue.formattedEta;
            final sched = widget.transferQueue.scheduleReason;
            final headline =
                sched != null &&
                    qTasks.any((t) => t.status == 'waitingSchedule')
                ? '⏸ $sched (${qTasks.length} ${qTasks.length == 1 ? "file" : "files"})'
                : '↑ ${qTasks.length} ${qTasks.length == 1 ? "file" : "files"} · ${AppFormatters.fmtBytes(sentB)} / ${AppFormatters.fmtBytes(totalB)}'
                      '${speedStr.isNotEmpty ? ' · $speedStr' : ''}'
                      '${etaStr.isNotEmpty ? ' · $etaStr' : ''}';
            return Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: InkWell(
                borderRadius: BorderRadius.circular(16),
                onTap: () {
                  Navigator.of(ctx).push(
                    MaterialPageRoute(
                      builder: (_) =>
                          TransfersScreen(queue: widget.transferQueue),
                    ),
                  );
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                  decoration: BoxDecoration(
                    color: widget.mutedBg,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: AppColors.accent.withValues(alpha: 0.4),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              headline,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '${(pct * 100).round()}%',
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: AppColors.accent,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(999),
                        child: LinearProgressIndicator(
                          value: pct,
                          minHeight: 5,
                          backgroundColor: Colors.white12,
                          valueColor: const AlwaysStoppedAnimation(
                            AppColors.accent,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
        if (widget.syncing && widget.transferQueue.activeTasks.isEmpty) ...[
          const SizedBox(height: 4),
          widget.syncTotal > 10
              ? ContainerSyncLoader(
                  current: widget.syncCurrent,
                  total: widget.syncTotal,
                  label: widget.syncLabel,
                  bytesDone: widget.syncBytesDone,
                  bytesTotal: widget.syncBytesTotal,
                  onCancel: widget.onCancelSync,
                )
              : DotMatrixLoader(
                  current: widget.syncCurrent,
                  total: widget.syncTotal,
                  bytesDone: widget.syncBytesDone,
                  bytesTotal: widget.syncBytesTotal,
                  onCancel: widget.onCancelSync,
                ),
          const SizedBox(height: 12),
        ],
        if (widget.activeDownloadJobs.isNotEmpty)
          ...widget.activeDownloadJobs.map((job) {
            final j = job as Map<String, dynamic>;
            final pct = ((j['progress_percent'] as num?) ?? 0).toDouble();
            return Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: widget.mutedBg,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: AppColors.accent.withValues(alpha: 0.35),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Text(
                          j['current_item'] as String? ?? 'Downloading...',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      Text(
                        '${pct.round()}%',
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: AppColors.accent,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  LinearProgressIndicator(
                    value: (pct / 100.0).clamp(0.0, 1.0),
                    minHeight: 3,
                  ),
                ],
              ),
            );
          }),
      ],
    );
  }

  Widget _buildAppsGrid(BuildContext context) {
    final driveName = widget.activeDrive?['drive'] as String?;
    final readOnly = widget.api.isReadOnly;
    final items = <AppGridItem>[
      AppGridItem(
        label: 'Gallery',
        icon: Icons.photo_library_outlined,
        color: const Color(0xFF38BDF8),
        onTap: widget.onOpenGallery,
      ),
      AppGridItem(
        label: 'Media',
        icon: Icons.movie_outlined,
        color: const Color(0xFFF43F5E),
        onTap: widget.onOpenVideos,
      ),
      AppGridItem(
        label: 'Files',
        icon: Icons.folder_outlined,
        color: const Color(0xFFF59E0B),
        onTap: widget.onOpenFiles,
      ),
      AppGridItem(
        label: 'Music',
        icon: Icons.music_note_outlined,
        color: const Color(0xFF4ADE80),
        onTap: widget.onOpenMusic,
      ),
      AppGridItem(
        label: 'Books',
        icon: Icons.menu_book_outlined,
        color: const Color(0xFF8B5CF6),
        onTap: () {
          Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) =>
                  BooksScreen(api: widget.api, activeDrive: driveName),
            ),
          );
        },
      ),
      AppGridItem(
        label: 'Documents',
        icon: Icons.description_outlined,
        color: const Color(0xFF0EA5E9),
        onTap: () {
          Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) =>
                  DocumentsScreen(api: widget.api, initialDrive: driveName),
            ),
          );
        },
      ),
      if (!readOnly) ...[
        AppGridItem(
          label: 'Sync',
          icon: Icons.sync_outlined,
          color: const Color(0xFFA855F7),
          onTap: widget.onSync,
        ),
        AppGridItem(
          label: 'Upload',
          icon: Icons.upload_file_outlined,
          color: const Color(0xFF06B6D4),
          onTap: widget.onUpload,
        ),
        AppGridItem(
          label: 'Download',
          icon: Icons.download_for_offline_outlined,
          color: const Color(0xFFEF4444),
          onTap: () {
            Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => DownloaderScreen(
                  api: widget.api,
                  onOpenMusic: widget.onOpenMusic,
                ),
              ),
            );
          },
        ),
        AppGridItem(
          label: 'Scan Media',
          icon: Icons.perm_media_outlined,
          color: const Color(0xFF2DD4BF),
          onTap: widget.onScanPhone,
        ),
      ],
    ];

    final isWide = MediaQuery.sizeOf(context).width >= 840;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: GridView.builder(
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        itemCount: items.length,
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: isWide ? 6 : 4,
          mainAxisSpacing: 12,
          crossAxisSpacing: 8,
          childAspectRatio: isWide ? 1.05 : 0.88,
        ),
        itemBuilder: (_, idx) {
          final it = items[idx];
          return CloudAppIcon(
            key: ValueKey(it.label),
            label: it.label,
            icon: it.icon,
            onTap: it.onTap,
            index: idx,
          );
        },
      ),
    );
  }
}
