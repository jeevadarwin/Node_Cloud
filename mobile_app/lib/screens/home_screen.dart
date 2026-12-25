import 'dart:ui';
import 'package:flutter/material.dart';
import '../services/api_client.dart';
import '../widgets/drive_cards.dart';
import '../widgets/sync_loaders.dart';

class HomeScreen extends StatelessWidget {
  final CloudApiClient api;
  final List<dynamic> drives;
  final Map<String, dynamic>? activeDrive;
  final bool loading;
  final bool authError;
  final bool cardsExpanded;
  final int carouselIndex;
  final int photoTotal;
  final int musicTrackCount;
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
  final VoidCallback onOpenApps;
  final VoidCallback onOpenSettings;
  final VoidCallback onExpandCards;
  final ValueChanged<int> onCarouselPageChanged;
  final ValueChanged<String> onSelectDrive;
  final void Function(int idx) onLongPressDrive;
  final ValueChanged<String> onShowSnack;
  final VoidCallback onCancelSync;

  const HomeScreen({
    super.key,
    required this.api,
    required this.drives,
    required this.activeDrive,
    required this.loading,
    required this.authError,
    required this.cardsExpanded,
    required this.carouselIndex,
    required this.photoTotal,
    required this.musicTrackCount,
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
    required this.onOpenApps,
    required this.onOpenSettings,
    required this.onExpandCards,
    required this.onCarouselPageChanged,
    required this.onSelectDrive,
    required this.onLongPressDrive,
    required this.onShowSnack,
    required this.onCancelSync,
  });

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
      child: cardsExpanded
          ? DriveCarousel(
              drives: drives,
              carouselIndex: carouselIndex,
              onPageChanged: onCarouselPageChanged,
              onSelectDrive: onSelectDrive,
              mutedBg: mutedBg,
              mutedFg: mutedFg,
            )
          : _buildHomeContent(),
    );
  }

  Widget _buildHomeContent() {
    final onlineDrives = drives.where((d) => d['available'] == true).toList();
    final totalFreeGb = onlineDrives.fold<double>(
      0.0,
      (sum, d) => sum + ((d['free_gb'] as num?)?.toDouble() ?? 0.0),
    );
    final freeText = onlineDrives.isNotEmpty
        ? '${totalFreeGb.toStringAsFixed(2)} GB'
        : (loading ? '...' : '-- GB');
    final subText = activeDrive != null && activeDrive!['available'] == true
        ? 'Active: ${activeDrive!['drive']} • ${activeDrive!['free_gb']} GB free  (${onlineDrives.length}/${drives.length} drives online)'
        : (drives.isNotEmpty
            ? '${onlineDrives.length}/${drives.length} drives online • Select an available drive'
            : 'Tap Settings to connect to server');

    final authLabel = authError
        ? 'Auth Required'
        : (api.serverAuthRequired == true
            ? 'Token Auth • LAN'
            : (api.serverAuthRequired == false ? 'Trusted LAN Only' : 'LAN'));
    final authColor = authError
        ? Colors.redAccent
        : (api.serverAuthRequired == true ? const Color(0xFF4ADE80) : Colors.amber);

    return RefreshIndicator(
      key: const ValueKey('home'),
      onRefresh: onRefresh,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(18, 6, 18, 24),
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  Text('Total free', style: TextStyle(fontSize: 13, color: mutedFg)),
                  const SizedBox(width: 4),
                  Icon(Icons.visibility_outlined, size: 14, color: mutedFg),
                ],
              ),
              GestureDetector(
                onTap: onOpenServerDialog,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                  decoration: BoxDecoration(
                    color: authColor.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: authColor.withValues(alpha: 0.4)),
                  ),
                  child: Text(
                    authLabel,
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: authColor),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            freeText,
            style: const TextStyle(
              fontSize: 40,
              fontWeight: FontWeight.w600,
              letterSpacing: -1.2,
              height: 1.05,
            ),
          ),
          const SizedBox(height: 6),
          Text(subText, style: TextStyle(fontSize: 13, color: mutedFg)),
          const SizedBox(height: 18),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 48),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                  ),
                  onPressed: onOpenApps,
                  icon: const Icon(Icons.apps_rounded, size: 19),
                  label: const Text('Apps'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 48),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                  ),
                  onPressed: onOpenSettings,
                  icon: const Icon(Icons.settings_outlined, size: 19),
                  label: const Text('Settings'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: SummaryCard(
                  title: 'Storage',
                  k1: 'Capacity',
                  v1: activeDrive?['total_gb'] != null ? '${activeDrive!['total_gb']} GB' : '--',
                  k2: 'Used',
                  v2: activeDrive?['used_gb'] != null ? '${activeDrive!['used_gb']} GB' : '--',
                  v2Color: const Color(0xFF4ADE80),
                  mutedBg: mutedBg,
                  mutedFg: mutedFg,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: SummaryCard(
                  title: 'Library',
                  k1: 'Gallery',
                  v1: '$photoTotal',
                  k2: 'Tracks',
                  v2: '$musicTrackCount',
                  v2Color: const Color(0xFF38BDF8),
                  mutedBg: mutedBg,
                  mutedFg: mutedFg,
                ),
              ),
            ],
          ),
          const SizedBox(height: 18),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'DRIVES (${onlineDrives.length}/${drives.length} ONLINE)',
                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: mutedFg, letterSpacing: 1.0),
              ),
              if (drives.isNotEmpty)
                GestureDetector(
                  onTap: onExpandCards,
                  child: const Text('Expand View', style: TextStyle(fontSize: 12, color: Color(0xFF38BDF8), fontWeight: FontWeight.w600)),
                ),
            ],
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: 182,
            child: drives.isEmpty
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
                    itemCount: drives.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 12),
                    itemBuilder: (_, idx) {
                      final d = drives[idx] as Map<String, dynamic>;
                      final isAvail = d['available'] == true;
                      final isActive = isAvail && d['drive'] == activeDrive?['drive'];
                      final driveName = d['drive']?.toString() ?? 'Drive';
                      return GestureDetector(
                        onTap: () {
                          if (!isAvail) {
                            onShowSnack('$driveName is disconnected');
                            return;
                          }
                          onSelectDrive(driveName);
                        },
                        onLongPress: () => onLongPressDrive(idx),
                        child: WalletCardWidget(
                          isDark: isActive || !isAvail,
                          isOffline: !isAvail,
                          title: isAvail ? '$driveName • ${d['free_gb']} GB free' : '$driveName • Disconnected',
                          badge: isActive ? 'Active' : (isAvail ? 'Online' : 'Offline'),
                          pathText: d['path'] as String?,
                        ),
                      );
                    },
                  ),
          ),
          if (syncing) ...[
            const SizedBox(height: 12),
            syncTotal > 10
                ? ContainerSyncLoader(
                    current: syncCurrent,
                    total: syncTotal,
                    label: syncLabel,
                    bytesDone: syncBytesDone,
                    bytesTotal: syncBytesTotal,
                    onCancel: onCancelSync,
                  )
                : DotMatrixLoader(
                    current: syncCurrent,
                    total: syncTotal,
                    bytesDone: syncBytesDone,
                    bytesTotal: syncBytesTotal,
                    onCancel: onCancelSync,
                  ),
          ],
        ],
      ),
    );
  }
}
