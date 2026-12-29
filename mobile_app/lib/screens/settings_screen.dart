import 'package:flutter/material.dart';

import '../core/app_theme.dart';
import '../services/api_client.dart';
import '../services/endpoint_manager.dart';
import '../services/app_lock_service.dart';
import '../services/audio_controller.dart';
import '../services/bandwidth_limiter.dart';
import '../services/offline_music_service.dart';
import '../services/transfer_queue.dart';
import '../widgets/audio_effects_sheet.dart';
import 'duplicates_screen.dart';
import 'paired_devices_screen.dart';
import 'similar_photos_screen.dart';
import 'storage_health_screen.dart';
import 'transfers_screen.dart';
import 'trash_screen.dart';

class SettingsScreen extends StatelessWidget {
  final bool isDark;
  final String bgStyle;
  final CloudApiClient api;
  final int drivesCount;
  final bool discoveringIp;
  final Color mutedBg;
  final Color mutedFg;
  final VoidCallback onBack;
  final VoidCallback onToggleTheme;
  final ValueChanged<String> onChangeBg;
  final VoidCallback onOpenServerDialog;
  final VoidCallback onScanQr;
  final VoidCallback onAutoDiscover;
  final Future<void> Function()? onClearCache;
  final Future<void> Function()? onUnpair;
  final AppLockService? appLock;
  final OfflineMusicService? offlineMusic;
  final AudioController? audio;
  final TransferQueueService? transferQueue;

  const SettingsScreen({
    super.key,
    required this.isDark,
    required this.bgStyle,
    required this.api,
    required this.drivesCount,
    required this.discoveringIp,
    required this.mutedBg,
    required this.mutedFg,
    required this.onBack,
    required this.onToggleTheme,
    required this.onChangeBg,
    required this.onOpenServerDialog,
    required this.onScanQr,
    required this.onAutoDiscover,
    this.onClearCache,
    this.onUnpair,
    this.appLock,
    this.offlineMusic,
    this.audio,
    this.transferQueue,
  });

  Color _parseAvatarColor(String hex) {
    final cleaned = hex.replaceAll('#', '').trim();
    if (cleaned.length == 6) {
      final val = int.tryParse('FF$cleaned', radix: 16);
      if (val != null) return Color(val);
    }
    return const Color(0xFF4F46E5);
  }

  @override
  Widget build(BuildContext context) {
    final initial = (api.profileName.isNotEmpty ? api.profileName[0] : 'O')
        .toUpperCase();
    final avatarBg = _parseAvatarColor(api.avatarColor);
    final profileSubtitle = api.isOwner
        ? 'Owner • Shared media & personal activity'
        : 'Shared media & personal activity';

    return ListView(
      key: const ValueKey('settings'),
      padding: const EdgeInsets.fromLTRB(18, 4, 18, 28),
      children: [
        Row(
          children: [
            IconButton(icon: const Icon(Icons.arrow_back), onPressed: onBack),
            const Text(
              'Settings',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: mutedBg,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: Colors.white10),
          ),
          child: Row(
            children: [
              CircleAvatar(
                radius: 20,
                backgroundColor: avatarBg,
                child: Text(
                  initial,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                    color: Colors.white,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      api.profileName,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      profileSubtitle,
                      style: TextStyle(fontSize: 12, color: mutedFg),
                    ),
                  ],
                ),
              ),
              if (api.deviceName.isNotEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.06),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    api.deviceName,
                    style: TextStyle(
                      fontSize: 11,
                      color: mutedFg,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        Text(
          'INTERFACE',
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w700,
            color: mutedFg,
            letterSpacing: 1.1,
          ),
        ),
        const SizedBox(height: 8),
        Container(
          decoration: BoxDecoration(
            color: mutedBg,
            borderRadius: BorderRadius.circular(18),
          ),
          child: Column(
            children: [
              SwitchListTile(
                secondary: Icon(
                  isDark ? Icons.dark_mode_outlined : Icons.light_mode_outlined,
                ),
                title: const Text(
                  'Dark Theme',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  isDark ? 'Dark mode enabled' : 'Light mode enabled',
                  style: TextStyle(fontSize: 12, color: mutedFg),
                ),
                value: isDark,
                onChanged: (_) => onToggleTheme(),
              ),
              const Divider(height: 1, indent: 16, endIndent: 16),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Background',
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 14,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: AppColors.bgChoices.map((c) {
                        final selected = bgStyle == c.$1;
                        return ChoiceChip(
                          avatar: CircleAvatar(
                            backgroundColor: c.$3,
                            radius: 8,
                          ),
                          label: Text(c.$2),
                          selected: selected,
                          onSelected: (_) => onChangeBg(c.$1),
                        );
                      }).toList(),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        Text(
          'CONNECTION',
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w700,
            color: mutedFg,
            letterSpacing: 1.1,
          ),
        ),
        const SizedBox(height: 8),
        ListenableBuilder(
          listenable: api.endpointManager,
          builder: (ctx, _) {
            final em = api.endpointManager;
            final (
              statusText,
              statusColor,
              statusIcon,
            ) = switch (em.routeMode) {
              RouteMode.lan => (
                em.lastLatencyMs != null
                    ? 'Connected via Local Wi-Fi (${em.lastLatencyMs}ms)'
                    : 'Connected via Local Wi-Fi',
                const Color(0xFF4ADE80),
                Icons.wifi_rounded,
              ),
              RouteMode.online => (
                em.lastLatencyMs != null
                    ? 'Connected Online (${em.lastLatencyMs}ms)'
                    : 'Connected Online',
                const Color(0xFF38BDF8),
                Icons.public_rounded,
              ),
              RouteMode.offline => (
                'Offline',
                const Color(0xFFF87171),
                Icons.cloud_off_rounded,
              ),
            };
            Future<void> editUrl({
              required String title,
              required String initial,
              required String hint,
              required bool isLocal,
            }) async {
              final ctrl = TextEditingController(text: initial);
              final saved = await showDialog<String>(
                context: ctx,
                builder: (dCtx) => AlertDialog(
                  title: Text(title),
                  content: TextField(
                    controller: ctrl,
                    keyboardType: TextInputType.url,
                    autofocus: true,
                    decoration: InputDecoration(
                      hintText: hint,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.of(dCtx).pop(),
                      child: const Text('Cancel'),
                    ),
                    FilledButton(
                      onPressed: () => Navigator.of(dCtx).pop(ctrl.text.trim()),
                      child: const Text('Save'),
                    ),
                  ],
                ),
              );
              ctrl.dispose();
              if (saved == null) return;
              if (isLocal) {
                await em.saveConfig(localUrl: saved);
              } else {
                await em.saveConfig(remoteUrl: saved);
              }
              await em.refreshRoute(force: true);
            }

            return Container(
              decoration: BoxDecoration(
                color: mutedBg,
                borderRadius: BorderRadius.circular(18),
              ),
              child: Column(
                children: [
                  ListTile(
                    leading: Icon(statusIcon, color: statusColor),
                    title: Text(
                      statusText,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    subtitle: em.syncPointerUrl.isNotEmpty
                        ? Text(
                            'Auto-Sync enabled',
                            style: TextStyle(fontSize: 12, color: mutedFg),
                          )
                        : null,
                    trailing: IconButton(
                      icon: const Icon(Icons.refresh_rounded, size: 20),
                      tooltip: 'Refresh Connection',
                      onPressed: em.isSwitching
                          ? null
                          : () => em.refreshRoute(force: true),
                    ),
                  ),
                  const Divider(height: 1),
                  ListTile(
                    leading: const Icon(
                      Icons.qr_code_scanner,
                      color: Color(0xFF4ADE80),
                    ),
                    title: const Text(
                      'Scan QR to Reconnect',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: onScanQr,
                  ),
                  const Divider(height: 1),
                  Theme(
                    data: Theme.of(ctx)
                        .copyWith(dividerColor: Colors.transparent),
                    child: ExpansionTile(
                      initiallyExpanded: false,
                      tilePadding: const EdgeInsets.symmetric(horizontal: 16),
                      leading: Icon(
                        Icons.tune_rounded,
                        size: 20,
                        color: mutedFg,
                      ),
                      title: Text(
                        'Advanced Connection',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: mutedFg,
                        ),
                      ),
                      children: [
                        ListTile(
                          leading: const Icon(Icons.dns_outlined),
                          title: const Text(
                            'Server & API Token',
                            style: TextStyle(fontWeight: FontWeight.w600),
                          ),
                          subtitle: Text(
                            api.apiToken.isNotEmpty
                                ? 'Token configured'
                                : 'No token set',
                            style: TextStyle(fontSize: 12, color: mutedFg),
                          ),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: onOpenServerDialog,
                        ),
                        ListTile(
                          leading: const Icon(Icons.router_outlined),
                          title: const Text(
                            'Local URL',
                            style: TextStyle(fontWeight: FontWeight.w600),
                          ),
                          subtitle: Text(
                            em.localBaseUrl.isNotEmpty
                                ? em.localBaseUrl
                                : 'Not set',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, color: mutedFg),
                          ),
                          trailing: const Icon(Icons.edit_outlined, size: 18),
                          onTap: () => editUrl(
                            title: 'Local URL',
                            initial: em.localBaseUrl,
                            hint: 'https://192.168.1.100:8000',
                            isLocal: true,
                          ),
                        ),
                        ListTile(
                          leading: const Icon(Icons.public_outlined),
                          title: const Text(
                            'Remote URL',
                            style: TextStyle(fontWeight: FontWeight.w600),
                          ),
                          subtitle: Text(
                            em.remoteBaseUrl.isNotEmpty
                                ? em.remoteBaseUrl
                                : 'Not set',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, color: mutedFg),
                          ),
                          trailing: const Icon(Icons.edit_outlined, size: 18),
                          onTap: () => editUrl(
                            title: 'Remote URL',
                            initial: em.remoteBaseUrl,
                            hint: 'https://nodecloud.example.com',
                            isLocal: false,
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 8, 16, 14),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text(
                                'Connection Mode',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: Theme.of(ctx).colorScheme.onSurface,
                                ),
                              ),
                              const SizedBox(height: 8),
                              SegmentedButton<RoutePreference>(
                                showSelectedIcon: false,
                                segments: const [
                                  ButtonSegment<RoutePreference>(
                                    value: RoutePreference.auto,
                                    label: Text('Auto'),
                                  ),
                                  ButtonSegment<RoutePreference>(
                                    value: RoutePreference.lanOnly,
                                    label: Text('LAN Only'),
                                  ),
                                  ButtonSegment<RoutePreference>(
                                    value: RoutePreference.onlineOnly,
                                    label: Text('Online Only'),
                                  ),
                                ],
                                selected: <RoutePreference>{em.routePreference},
                                onSelectionChanged: (sel) async {
                                  if (sel.isEmpty) return;
                                  await em.saveConfig(preference: sel.first);
                                  await em.refreshRoute(force: true);
                                },
                              ),
                              const SizedBox(height: 10),
                              OutlinedButton.icon(
                                icon: em.isSwitching
                                    ? const SizedBox(
                                        width: 16,
                                        height: 16,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      )
                                    : const Icon(
                                        Icons.speed_outlined,
                                        size: 18,
                                      ),
                                label: Text(
                                  em.isSwitching
                                      ? 'Testing Routes...'
                                      : 'Test & Switch Route',
                                ),
                                onPressed: em.isSwitching
                                    ? null
                                    : () async {
                                        final mode = await em.refreshRoute(
                                          force: true,
                                        );
                                        if (!ctx.mounted) return;
                                        final ms = em.lastLatencyMs;
                                        final modeName = switch (mode) {
                                          RouteMode.lan => 'LAN',
                                          RouteMode.online => 'Online',
                                          RouteMode.offline => 'Offline',
                                        };
                                        final latencyText = ms != null
                                            ? ' (${ms}ms)'
                                            : '';
                                        ScaffoldMessenger.of(ctx).showSnackBar(
                                          SnackBar(
                                            content: Text(
                                              'Active route: $modeName$latencyText',
                                            ),
                                          ),
                                        );
                                      },
                              ),
                            ],
                          ),
                        ),
                        ListTile(
                          leading: discoveringIp
                              ? const SizedBox(
                                  width: 22,
                                  height: 22,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(
                                  Icons.wifi_find,
                                  color: Color(0xFF38BDF8),
                                ),
                          title: const Text(
                            'Auto-Discover Server IP',
                            style: TextStyle(fontWeight: FontWeight.w600),
                          ),
                          onTap: discoveringIp ? null : onAutoDiscover,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            );
          },
        ),
        const SizedBox(height: 18),
        Text(
          'SECURITY & CACHE',
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w700,
            color: mutedFg,
            letterSpacing: 1.1,
          ),
        ),
        const SizedBox(height: 8),
        Container(
          decoration: BoxDecoration(
            color: mutedBg,
            borderRadius: BorderRadius.circular(18),
          ),
          child: Column(
            children: [
              ListTile(
                leading: const Icon(
                  Icons.verified_user_outlined,
                  color: Color(0xFF4ADE80),
                ),
                title: const Text(
                  'Device Role & Server Identity',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  'Role: ${api.deviceRole.toUpperCase()}${api.savedServerId.isNotEmpty ? " • ID: ${api.savedServerId.substring(0, api.savedServerId.length > 8 ? 8 : api.savedServerId.length)}..." : ""}',
                  style: TextStyle(fontSize: 12, color: mutedFg),
                ),
              ),
              if (api.isAdmin && api.isOwner) ...[
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(
                    Icons.devices_other,
                    color: Color(0xFF60A5FA),
                  ),
                  title: const Text(
                    'Paired Devices & Activity',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  subtitle: Text(
                    'View paired clients, revoke tokens, inspect audit log',
                    style: TextStyle(fontSize: 12, color: mutedFg),
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => PairedDevicesScreen(api: api),
                      ),
                    );
                  },
                ),
              ],
              if (appLock != null) ...[
                const Divider(height: 1),
                ListenableBuilder(
                  listenable: appLock!,
                  builder: (ctx, _) => Column(
                    children: [
                      SwitchListTile(
                        secondary: const Icon(
                          Icons.lock_outline,
                          color: Color(0xFF38BDF8),
                        ),
                        title: const Text(
                          'App Lock (PIN / Biometrics)',
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(
                          appLock!.enabled
                              ? 'Require unlock on launch / resume'
                              : 'Disabled',
                          style: TextStyle(fontSize: 12, color: mutedFg),
                        ),
                        value: appLock!.enabled,
                        onChanged: (val) async {
                          if (val) {
                            final pinCtrl = TextEditingController();
                            final pin = await showDialog<String>(
                              context: ctx,
                              builder: (d) => AlertDialog(
                                title: const Text('Set 4–6 Digit PIN'),
                                content: TextField(
                                  controller: pinCtrl,
                                  keyboardType: TextInputType.number,
                                  obscureText: true,
                                  maxLength: 6,
                                  decoration: const InputDecoration(
                                    hintText: 'Enter 4–6 digits',
                                  ),
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () => Navigator.pop(d),
                                    child: const Text('Cancel'),
                                  ),
                                  FilledButton(
                                    onPressed: () {
                                      final p = pinCtrl.text.trim();
                                      if (p.length >= 4 &&
                                          p.length <= 6 &&
                                          int.tryParse(p) != null) {
                                        Navigator.pop(d, p);
                                      }
                                    },
                                    child: const Text('Enable'),
                                  ),
                                ],
                              ),
                            );
                            if (pin != null) {
                              await appLock!.enableWithPin(pin);
                              if (await appLock!.canUseBiometrics()) {
                                await appLock!.setBiometricsEnabled(true);
                              }
                            }
                          } else {
                            await appLock!.disable();
                          }
                        },
                      ),
                      if (appLock!.enabled) ...[
                        const Divider(height: 1, indent: 16, endIndent: 16),
                        SwitchListTile(
                          secondary: const Icon(
                            Icons.fingerprint,
                            color: Color(0xFF4ADE80),
                          ),
                          title: const Text(
                            'Use Biometrics',
                            style: TextStyle(fontWeight: FontWeight.w600),
                          ),
                          value: appLock!.biometricsEnabled,
                          onChanged: (v) => appLock!.setBiometricsEnabled(v),
                        ),
                        const Divider(height: 1, indent: 16, endIndent: 16),
                        ListTile(
                          leading: const Icon(Icons.timer_outlined),
                          title: const Text(
                            'Lock Delay',
                            style: TextStyle(fontWeight: FontWeight.w600),
                          ),
                          trailing: DropdownButton<int>(
                            value: appLock!.lockDelaySeconds,
                            underline: const SizedBox.shrink(),
                            items: const [
                              DropdownMenuItem(
                                value: 0,
                                child: Text('Immediately'),
                              ),
                              DropdownMenuItem(
                                value: 60,
                                child: Text('1 minute'),
                              ),
                              DropdownMenuItem(
                                value: 300,
                                child: Text('5 minutes'),
                              ),
                            ],
                            onChanged: (v) {
                              if (v != null) appLock!.setLockDelay(v);
                            },
                          ),
                        ),
                      ],
                      const Divider(height: 1, indent: 16, endIndent: 16),
                      SwitchListTile(
                        secondary: const Icon(
                          Icons.visibility_off_outlined,
                          color: Color(0xFFA855F7),
                        ),
                        title: const Text(
                          'Hide Screen in Recents',
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(
                          'Prevents app switcher screenshots (FLAG_SECURE)',
                          style: TextStyle(fontSize: 12, color: mutedFg),
                        ),
                        value: appLock!.hideInRecents,
                        onChanged: (v) => appLock!.setHideInRecents(v),
                      ),
                    ],
                  ),
                ),
              ],
              const Divider(height: 1),
              if (audio != null) ...[
                ListenableBuilder(
                  listenable: audio!,
                  builder: (ctx, _) => ListTile(
                    leading: const Icon(
                      Icons.equalizer,
                      color: Color(0xFF38BDF8),
                    ),
                    title: const Text(
                      'Music Audio Effects & EQ',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                    subtitle: Text(
                      'Crossfade: ${audio!.crossfadeSeconds == 0 ? "Off (Gapless)" : "${audio!.crossfadeSeconds}s"} • EQ: ${audio!.eqEnabled ? audio!.eqPreset : "Off"}',
                      style: TextStyle(fontSize: 12, color: mutedFg),
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => showAudioEffectsSheet(ctx, audio!),
                  ),
                ),
                const Divider(height: 1),
              ],
              if (transferQueue != null) ...[
                ListenableBuilder(
                  listenable: transferQueue!,
                  builder: (ctx, _) => ListTile(
                    leading: const Icon(Icons.tune, color: Color(0xFF38BDF8)),
                    title: const Text(
                      'Transfer Settings & Limits',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                    subtitle: Text(
                      'Concurrent: ${transferQueue!.maxConcurrentTransfers} • Upload: ${BandwidthLimiter.formatLimit(transferQueue!.limiter.uploadLimitKbps)}',
                      style: TextStyle(fontSize: 12, color: mutedFg),
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => showTransferSettingsSheet(ctx, transferQueue!),
                  ),
                ),
                const Divider(height: 1),
              ],
              if (offlineMusic != null) ...[
                ListenableBuilder(
                  listenable: offlineMusic!,
                  builder: (_, _) {
                    final used = AppFormatters.fmtBytes(
                      offlineMusic!.totalBytesUsed,
                    );
                    return Column(
                      children: [
                        ListTile(
                          leading: const Icon(
                            Icons.library_music_outlined,
                            color: Color(0xFF10B981),
                          ),
                          title: const Text(
                            'Offline Music',
                            style: TextStyle(fontWeight: FontWeight.w600),
                          ),
                          subtitle: Text(
                            '${offlineMusic!.offlineTracks.length} tracks • $used saved for offline playback',
                            style: TextStyle(fontSize: 12, color: mutedFg),
                          ),
                        ),
                        const Divider(height: 1, indent: 16, endIndent: 16),
                        ListTile(
                          leading: const Icon(
                            Icons.delete_sweep_outlined,
                            color: Color(0xFFF59E0B),
                          ),
                          title: Text(
                            'Clear Offline Music (${api.profileName})',
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                          onTap: offlineMusic!.offlineTracks.isEmpty
                              ? null
                              : () => offlineMusic!.clearCurrentProfile(),
                        ),
                        const Divider(height: 1, indent: 16, endIndent: 16),
                        ListTile(
                          leading: const Icon(
                            Icons.delete_forever_outlined,
                            color: Colors.redAccent,
                          ),
                          title: const Text(
                            'Clear All Profiles Offline Music',
                            style: TextStyle(fontWeight: FontWeight.w600),
                          ),
                          onTap: offlineMusic!.totalBytesAllProfiles == 0
                              ? null
                              : () => offlineMusic!.clearAll(),
                        ),
                        const Divider(height: 1),
                      ],
                    );
                  },
                ),
              ],
              ListTile(
                leading: const Icon(
                  Icons.cleaning_services_outlined,
                  color: Color(0xFFF59E0B),
                ),
                title: const Text(
                  'Clear Local Media Cache',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  'Remove cached thumbnails and artwork from this phone',
                  style: TextStyle(fontSize: 12, color: mutedFg),
                ),
                onTap: onClearCache,
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.link_off, color: Color(0xFFEF4444)),
                title: const Text(
                  'Unpair / Disconnect Server',
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    color: Color(0xFFEF4444),
                  ),
                ),
                subtitle: Text(
                  'Erase token, server ID, and cached thumbnails',
                  style: TextStyle(fontSize: 12, color: mutedFg),
                ),
                onTap: onUnpair,
              ),
            ],
          ),
        ),
        if (!api.isUploadOnly) ...[
          const SizedBox(height: 18),
          Text(
            'DATA & SAFETY',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: mutedFg,
              letterSpacing: 1.1,
            ),
          ),
          const SizedBox(height: 8),
          Container(
            decoration: BoxDecoration(
              color: mutedBg,
              borderRadius: BorderRadius.circular(18),
            ),
            child: Column(
              children: [
                if (!api.isReadOnly) ...[
                  ListTile(
                    leading: const Icon(
                      Icons.delete_outline,
                      color: Color(0xFFF59E0B),
                    ),
                    title: const Text(
                      'Recycle Bin (30 Days)',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                    subtitle: Text(
                      'Restore or permanently purge deleted items',
                      style: TextStyle(fontSize: 12, color: mutedFg),
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => TrashScreen(api: api),
                        ),
                      );
                    },
                  ),
                  const Divider(height: 1),
                  ListTile(
                    leading: const Icon(
                      Icons.auto_fix_high_outlined,
                      color: Color(0xFF38BDF8),
                    ),
                    title: const Text(
                      'Duplicate Manager',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                    subtitle: Text(
                      'Scan exact SHA-256 duplicates safely',
                      style: TextStyle(fontSize: 12, color: mutedFg),
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => DuplicatesScreen(api: api),
                        ),
                      );
                    },
                  ),
                  const Divider(height: 1),
                  ListTile(
                    leading: const Icon(
                      Icons.burst_mode_outlined,
                      color: Color(0xFFA855F7),
                    ),
                    title: const Text(
                      'Similar Photos Review',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                    subtitle: Text(
                      'Review visually similar burst shots safely',
                      style: TextStyle(fontSize: 12, color: mutedFg),
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => SimilarPhotosScreen(api: api),
                        ),
                      );
                    },
                  ),
                  const Divider(height: 1),
                ],
                ListTile(
                  leading: const Icon(
                    Icons.health_and_safety_outlined,
                    color: Color(0xFF4ADE80),
                  ),
                  title: const Text(
                    'Storage Health & Backups',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  subtitle: Text(
                    'Disk SMART health, capacity alerts, and backup times',
                    style: TextStyle(fontSize: 12, color: mutedFg),
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => StorageHealthScreen(api: api),
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 18),
        Text(
          'ABOUT',
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w700,
            color: mutedFg,
            letterSpacing: 1.1,
          ),
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: mutedBg,
            borderRadius: BorderRadius.circular(18),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Node Cloud',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 4),
              Text(
                'Personal offline-first media, gallery, files, and music server client.',
                style: TextStyle(fontSize: 13, color: mutedFg),
              ),
              const SizedBox(height: 10),
              Text(
                'Version 1.0.0 • $drivesCount drive(s) configured',
                style: TextStyle(fontSize: 12, color: mutedFg),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
