import 'dart:ui';

import 'package:flutter/material.dart';

import '../core/models.dart';
import '../services/api_client.dart';
import 'qr_scanner_screen.dart';

void showUndoTrashSnackBar(
  BuildContext context, {
  required CloudApiClient api,
  required int? trashId,
  required String label,
  Future<void> Function()? onRestored,
}) {
  if (!context.mounted) return;
  final messenger = ScaffoldMessenger.of(context);
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(
    SnackBar(
      duration: const Duration(seconds: 6),
      behavior: SnackBarBehavior.floating,
      content: Text('Moved "$label" to Recycle Bin'),
      action: trashId == null
          ? null
          : SnackBarAction(
              label: 'Undo',
              onPressed: () async {
                try {
                  await api.restoreTrash(trashId);
                  await onRestored?.call();
                } catch (_) {}
              },
            ),
    ),
  );
}

class FloatingActionMenuOverlay extends StatelessWidget {
  final Animation<double> animation;
  final String title;
  final List<FamOption> options;

  const FloatingActionMenuOverlay({
    super.key,
    required this.animation,
    required this.title,
    required this.options,
  });

  @override
  Widget build(BuildContext context) {
    final curved = CurvedAnimation(
      parent: animation,
      curve: Curves.easeOutBack,
    );
    return Material(
      type: MaterialType.transparency,
      child: Stack(
        children: [
          GestureDetector(
            onTap: () => Navigator.pop(context),
            child: BackdropFilter(
              filter: ImageFilter.blur(
                sigmaX: 6.0 * animation.value,
                sigmaY: 6.0 * animation.value,
              ),
              child: Container(color: Colors.transparent),
            ),
          ),
          Positioned(
            right: 20,
            bottom: 84 + MediaQuery.of(context).padding.bottom,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              mainAxisSize: MainAxisSize.min,
              children: [
                FadeTransition(
                  opacity: animation,
                  child: Container(
                    margin: const EdgeInsets.only(bottom: 10),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xCC111111),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 11,
                      ),
                    ),
                  ),
                ),
                ...List.generate(options.length, (i) {
                  final opt = options[i];
                  final start = (i * 0.08).clamp(0.0, 0.5);
                  final itemAnim = CurvedAnimation(
                    parent: animation,
                    curve: Interval(start, 1.0, curve: Curves.easeOutCubic),
                  );
                  return AnimatedBuilder(
                    animation: itemAnim,
                    builder: (_, child) {
                      final blur = (1.0 - itemAnim.value) * 8.0;
                      return Opacity(
                        opacity: itemAnim.value.clamp(0.0, 1.0),
                        child: Transform.translate(
                          offset: Offset(
                            (1.0 - itemAnim.value) * 20.0,
                            (1.0 - itemAnim.value) * 8.0,
                          ),
                          child: ImageFiltered(
                            imageFilter: ImageFilter.blur(
                              sigmaX: blur,
                              sigmaY: blur,
                            ),
                            child: child,
                          ),
                        ),
                      );
                    },
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: InkWell(
                        onTap: opt.onTap,
                        borderRadius: BorderRadius.circular(12),
                        child: Container(
                          height: 38,
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          decoration: BoxDecoration(
                            color: const Color(0xD8111111),
                            borderRadius: BorderRadius.circular(12),
                            boxShadow: const [
                              BoxShadow(color: Colors.black38, blurRadius: 16),
                            ],
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                opt.icon,
                                size: 16,
                                color: opt.isDanger
                                    ? Colors.redAccent
                                    : Colors.white,
                              ),
                              const SizedBox(width: 8),
                              Text(
                                opt.label,
                                style: TextStyle(
                                  color: opt.isDanger
                                      ? Colors.redAccent
                                      : Colors.white,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  );
                }),
                const SizedBox(height: 2),
                GestureDetector(
                  onTap: () => Navigator.pop(context),
                  child: Container(
                    width: 42,
                    height: 42,
                    decoration: const BoxDecoration(
                      shape: BoxShape.circle,
                      color: Color(0xD8111111),
                      boxShadow: [
                        BoxShadow(color: Colors.black45, blurRadius: 16),
                      ],
                    ),
                    child: Transform.rotate(
                      angle: curved.value * 0.785398,
                      child: const Icon(Icons.add, color: Colors.white),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

Future<void> showServerConfigDialog({
  required BuildContext context,
  required CloudApiClient api,
  required bool discoveringIp,
  required Future<void> Function() onAutoDiscover,
  required Future<void> Function() onSaved,
  String? promptReason,
}) async {
  final ctrl = TextEditingController(text: api.baseUrl);
  final tokenCtrl = TextEditingController(text: api.apiToken);
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Server & API Token'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (promptReason != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Text(
                promptReason,
                style: const TextStyle(fontSize: 12, color: Colors.amber),
              ),
            ),
          TextField(
            controller: ctrl,
            decoration: const InputDecoration(
              labelText: 'Server Address',
              hintText: 'http://192.168.1.100:8000',
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: tokenCtrl,
            obscureText: true,
            readOnly: promptReason != null && tokenCtrl.text.isNotEmpty,
            decoration: InputDecoration(
              labelText: promptReason != null && tokenCtrl.text.isNotEmpty
                  ? 'Saved Device API Token'
                  : 'Device API Token (Pair via Admin QR)',
              hintText: 'Paste the full pairing token from your PC admin panel',
              helperText: promptReason != null && tokenCtrl.text.isNotEmpty
                  ? 'Use Scan Pairing QR to refresh this saved token.'
                  : null,
            ),
          ),
        ],
      ),
      actions: [
        TextButton.icon(
          onPressed: () async {
            final navigator = Navigator.of(ctx);
            final messenger = ScaffoldMessenger.of(context);
            final scanned = await navigator.push<Map<String, String>>(
              MaterialPageRoute(builder: (_) => const QrPairingScreen()),
            );
            if (scanned != null) {
              await api.applyPairing(
                url: scanned['url']!,
                remoteUrl: scanned['remote_url'] ?? '',
                syncPointerUrl: scanned['sync_pointer_url'] ?? '',
                syncKey: scanned['sync_key'] ?? '',
                token: scanned['token']!,
                serverId: scanned['server_id'] ?? '',
                role: scanned['role'] ?? 'admin',
                device: scanned['device'] ?? 'Device',
                certSha256:
                    scanned['tls_fingerprint'] ?? scanned['cert_sha256'] ?? '',
                profileId: int.tryParse(scanned['profile_id'] ?? ''),
                profileName: scanned['profile_name'] ?? '',
                tailcatAddress: scanned['tailcat_address'] ?? '',
                pairedDeviceId: int.tryParse(scanned['device_id'] ?? ''),
              );
              await api.ensureAndRegisterHardwareKey();
              await api.fetchAuthMe();
              try {
                await api.getStorage();
                navigator.pop(false);
                await onSaved();
                messenger.showSnackBar(
                  SnackBar(
                    content: Text('Paired as ${scanned['device']}'),
                    behavior: SnackBarBehavior.floating,
                  ),
                );
              } catch (e) {
                ctrl.text = scanned['url']!;
                tokenCtrl.text = scanned['token']!;
                messenger.showSnackBar(
                  SnackBar(
                    content: Text('QR saved, verify failed: $e'),
                    behavior: SnackBarBehavior.floating,
                  ),
                );
              }
            }
          },
          icon: const Icon(Icons.qr_code_scanner, size: 18),
          label: const Text('Scan Pairing QR'),
        ),
        TextButton.icon(
          onPressed: discoveringIp
              ? null
              : () async {
                  Navigator.pop(ctx, false);
                  await onAutoDiscover();
                },
          icon: const Icon(Icons.wifi_find, size: 18),
          label: const Text('Auto-Discover'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('Cancel'),
        ),
        if (promptReason == null || tokenCtrl.text.trim().isEmpty)
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Save'),
          ),
      ],
    ),
  );
  if (ok == true) {
    if (ctrl.text.trim().isNotEmpty) {
      await api.saveUrl(ctrl.text, refresh: true);
    }
    await api.saveToken(tokenCtrl.text);
    await onSaved();
  }
}

Future<void> showCreatePlaylistModal({
  required BuildContext context,
  required CloudApiClient api,
  required List<dynamic> musicLibrary,
  required Future<void> Function() onCreated,
}) async {
  final nameCtrl = TextEditingController();
  final selectedIds = <int>{};
  bool byFolder = false;
  Map<String, dynamic>? selectedFolder;
  final folders = await api.getMusicFolders();
  if (!context.mounted) return;
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDlgState) => AlertDialog(
        title: const Text('New Playlist'),
        content: SizedBox(
          width: double.maxFinite,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameCtrl,
                autofocus: true,
                decoration: const InputDecoration(hintText: 'Playlist name'),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  ChoiceChip(
                    label: const Text('Pick Tracks'),
                    selected: !byFolder,
                    onSelected: (_) => setDlgState(() => byFolder = false),
                  ),
                  const SizedBox(width: 8),
                  ChoiceChip(
                    label: const Text('From Folder'),
                    selected: byFolder,
                    onSelected: (_) => setDlgState(() => byFolder = true),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              if (byFolder)
                SizedBox(
                  height: 220,
                  child: folders.isEmpty
                      ? const Center(child: Text('No music folders found'))
                      : ListView.builder(
                          itemCount: folders.length,
                          itemBuilder: (_, idx) {
                            final f = folders[idx] as Map<String, dynamic>;
                            final isSel =
                                selectedFolder?['drive'] == f['drive'] &&
                                selectedFolder?['folder'] == f['folder'];
                            return ListTile(
                              dense: true,
                              selected: isSel,
                              leading: Icon(
                                isSel
                                    ? Icons.folder_open
                                    : Icons.folder_outlined,
                              ),
                              title: Text(
                                f['label'] as String? ?? '',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                '${f['drive']} • ${f['count']} track(s)',
                              ),
                              trailing: isSel
                                  ? const Icon(
                                      Icons.check,
                                      color: Color(0xFF38BDF8),
                                    )
                                  : null,
                              onTap: () {
                                setDlgState(() {
                                  selectedFolder = f;
                                  if (nameCtrl.text.trim().isEmpty) {
                                    final lbl = (f['label'] as String? ?? '')
                                        .split('/')
                                        .last;
                                    if (lbl.isNotEmpty &&
                                        lbl != '(Drive Root)') {
                                      nameCtrl.text = lbl;
                                    }
                                  }
                                });
                              },
                            );
                          },
                        ),
                )
              else if (musicLibrary.isNotEmpty)
                SizedBox(
                  height: 220,
                  child: ListView.builder(
                    itemCount: musicLibrary.length,
                    itemBuilder: (_, idx) {
                      final t = musicLibrary[idx] as Map<String, dynamic>;
                      final tid = t['id'] as int;
                      final checked = selectedIds.contains(tid);
                      return CheckboxListTile(
                        dense: true,
                        value: checked,
                        title: Text(
                          t['title'] as String? ?? '',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          t['artist'] as String? ?? '',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onChanged: (v) {
                          setDlgState(() {
                            if (v == true) {
                              selectedIds.add(tid);
                            } else {
                              selectedIds.remove(tid);
                            }
                          });
                        },
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Create'),
          ),
        ],
      ),
    ),
  );
  if (ok == true && nameCtrl.text.trim().isNotEmpty) {
    if (byFolder && selectedFolder != null) {
      await api.createPlaylist(
        nameCtrl.text.trim(),
        const [],
        selectedFolder!['drive'] as String?,
        selectedFolder!['folder'] as String?,
      );
    } else {
      await api.createPlaylist(nameCtrl.text.trim(), selectedIds.toList());
    }
    await onCreated();
  }
}
