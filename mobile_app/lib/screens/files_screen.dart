import 'package:flutter/material.dart';
import '../core/app_theme.dart';
import '../core/models.dart';
import '../services/api_client.dart';
import '../widgets/dialogs.dart';
import 'trash_screen.dart';

class FilesScreen extends StatelessWidget {
  final CloudApiClient api;
  final String? currentDrive;
  final String currentPath;
  final List<dynamic> files;
  final Map<String, String>? clipboard;
  final bool appLoading;
  final bool selectingFiles;
  final Set<String> selectedFilePaths;
  final Color mutedBg;
  final Color mutedFg;
  final VoidCallback? onBack;
  final Future<void> Function() onRefresh;
  final ValueChanged<String> onOpenFolder;
  final ValueChanged<Map<String, dynamic>> onPlayAudio;
  final ValueChanged<String> onToggleSelect;
  final VoidCallback onEnterSelection;
  final VoidCallback onSelectAllToggle;
  final VoidCallback onCancelSelection;
  final VoidCallback onDeleteSelected;
  final VoidCallback onCancelClipboard;
  final ValueChanged<Map<String, String>> onSetClipboard;
  final Future<void> Function() onPaste;
  final VoidCallback onScanPdfs;
  final VoidCallback onAddPdfs;
  final VoidCallback onUploadFiles;
  final Future<void> Function() onAfterDeleteItem;
  final bool hasMoreFiles;
  final bool loadingMoreFiles;
  final VoidCallback? onLoadMoreFiles;

  const FilesScreen({
    super.key,
    required this.api,
    required this.currentDrive,
    required this.currentPath,
    required this.files,
    required this.clipboard,
    required this.appLoading,
    required this.selectingFiles,
    required this.selectedFilePaths,
    required this.mutedBg,
    required this.mutedFg,
    this.onBack,
    required this.onRefresh,
    required this.onOpenFolder,
    required this.onPlayAudio,
    required this.onToggleSelect,
    required this.onEnterSelection,
    required this.onSelectAllToggle,
    required this.onCancelSelection,
    required this.onDeleteSelected,
    required this.onCancelClipboard,
    required this.onSetClipboard,
    required this.onPaste,
    required this.onScanPdfs,
    required this.onAddPdfs,
    required this.onUploadFiles,
    required this.onAfterDeleteItem,
    this.hasMoreFiles = false,
    this.loadingMoreFiles = false,
    this.onLoadMoreFiles,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      key: const ValueKey('files'),
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 6),
          child: selectingFiles
              ? Row(
                  children: [
                    Text('${selectedFilePaths.length} selected', style: const TextStyle(fontWeight: FontWeight.w600)),
                    const Spacer(),
                    TextButton(
                      onPressed: onSelectAllToggle,
                      child: Text(selectedFilePaths.length == files.length ? 'Clear' : 'All'),
                    ),
                    TextButton(
                      onPressed: onCancelSelection,
                      child: const Text('Cancel'),
                    ),
                    if (!api.isReadOnly)
                      FilledButton.icon(
                        style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
                        onPressed: selectedFilePaths.isEmpty ? null : onDeleteSelected,
                        icon: const Icon(Icons.delete_outline, size: 16),
                        label: const Text('Delete'),
                      ),
                  ],
                )
              : Row(
                  children: [
                    if (onBack != null)
                      IconButton(
                        icon: const Icon(Icons.arrow_back),
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(),
                        onPressed: onBack,
                      ),
                    if (onBack != null) const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        '${currentDrive ?? ""}/$currentPath',
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13, color: mutedFg),
                      ),
                    ),
                    if (files.isNotEmpty && !api.isReadOnly)
                      TextButton(
                        onPressed: onEnterSelection,
                        child: const Text('Select'),
                      ),
                    if (!api.isReadOnly) ...[
                      IconButton(
                        tooltip: 'Recycle Bin',
                        icon: const Icon(Icons.delete_outline, size: 20),
                        onPressed: () {
                          Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => TrashScreen(api: api, onChanged: onRefresh),
                            ),
                          );
                        },
                      ),
                      TextButton.icon(
                        onPressed: () {
                          showModalBottomSheet(
                            context: context,
                            builder: (ctx) => SafeArea(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  ListTile(
                                    leading: const Icon(Icons.document_scanner_outlined),
                                    title: const Text('Scan Phone for PDFs'),
                                    subtitle: const Text('Scans Download & Documents into PDFs/'),
                                    onTap: () {
                                      Navigator.pop(ctx);
                                      onScanPdfs();
                                    },
                                  ),
                                  ListTile(
                                    leading: const Icon(Icons.picture_as_pdf_outlined),
                                    title: const Text('Add PDF Manually'),
                                    onTap: () {
                                      Navigator.pop(ctx);
                                      onAddPdfs();
                                    },
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                        icon: const Icon(Icons.picture_as_pdf_outlined, size: 18),
                        label: const Text('PDFs'),
                      ),
                      TextButton.icon(
                        onPressed: () => _createFolderDialog(context),
                        icon: const Icon(Icons.create_new_folder_outlined, size: 18),
                        label: const Text('Folder'),
                      ),
                      FilledButton(
                        onPressed: onUploadFiles,
                        child: const Text('Upload'),
                      ),
                    ],
                  ],
                ),
        ),
        if (clipboard != null)
          Container(
            margin: const EdgeInsets.symmetric(horizontal: 18, vertical: 4),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: mutedBg,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFF38BDF8)),
            ),
            child: Row(
              children: [
                Expanded(child: Text('Cut: ${clipboard!['name']}', overflow: TextOverflow.ellipsis)),
                TextButton(
                  onPressed: onCancelClipboard,
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  onPressed: onPaste,
                  child: const Text('Paste'),
                ),
              ],
            ),
          ),
        Expanded(
          child: appLoading
              ? const Center(child: CircularProgressIndicator())
              : RefreshIndicator(
                  onRefresh: onRefresh,
                  child: files.isEmpty
                      ? ListView(
                          children: [
                            const SizedBox(height: 80),
                            Center(child: Text('Empty folder', style: TextStyle(color: mutedFg))),
                          ],
                        )
                      : ListView.builder(
                          padding: const EdgeInsets.fromLTRB(14, 4, 14, 24),
                          itemCount: files.length + (hasMoreFiles ? 1 : 0),
                          itemBuilder: (_, idx) {
                            if (idx >= files.length) {
                              return Padding(
                                padding: const EdgeInsets.symmetric(vertical: 12),
                                child: Center(
                                  child: loadingMoreFiles
                                      ? const CircularProgressIndicator()
                                      : OutlinedButton.icon(
                                          onPressed: onLoadMoreFiles,
                                          icon: const Icon(Icons.expand_more),
                                          label: const Text('Load more'),
                                        ),
                                ),
                              );
                            }
                            final item = files[idx] as Map<String, dynamic>;
                            final type = item['type'] as String;
                            final relPath = item['relative_path'] as String;
                            final isSelected = selectedFilePaths.contains(relPath);
                            return ListTile(
                              selected: isSelected,
                              selectedTileColor: const Color(0xFF38BDF8).withValues(alpha: 0.14),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                              leading: CircleAvatar(
                                backgroundColor: isSelected ? const Color(0xFF38BDF8) : mutedBg,
                                child: Icon(
                                  isSelected
                                      ? Icons.check
                                      : type == 'folder'
                                          ? Icons.folder_outlined
                                          : type == 'audio'
                                              ? Icons.music_note_outlined
                                              : Icons.insert_drive_file_outlined,
                                  size: 18,
                                  color: isSelected ? Colors.black : null,
                                ),
                              ),
                              title: Text(item['name'] as String, maxLines: 1, overflow: TextOverflow.ellipsis),
                              subtitle: Text(type == 'folder' ? 'Folder' : '${type.toUpperCase()} • ${AppFormatters.fmtBytes(item['size'] as int)}'),
                              onLongPress: () => onToggleSelect(relPath),
                              onTap: () {
                                if (selectingFiles) {
                                  onToggleSelect(relPath);
                                  return;
                                }
                                if (type == 'folder') {
                                  onOpenFolder(relPath);
                                } else if (type == 'audio') {
                                  onPlayAudio({
                                    'id': 0,
                                    'drive': currentDrive,
                                    'rel_path': relPath,
                                    'title': item['name'],
                                    'artist': 'Local File',
                                    'album': '',
                                  });
                                }
                              },
                              trailing: selectingFiles
                                  ? null
                                  : IconButton(
                                      icon: const Icon(Icons.more_vert),
                                      onPressed: () => _openFileOptions(context, item),
                                    ),
                            );
                          },
                        ),
                ),
        ),
      ],
    );
  }

  Future<void> _createFolderDialog(BuildContext context) async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('New Folder'),
        content: TextField(controller: ctrl, autofocus: true, decoration: const InputDecoration(hintText: 'Folder name')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Create')),
        ],
      ),
    );
    if (ok == true && ctrl.text.trim().isNotEmpty && currentDrive != null) {
      await api.mkdir(currentDrive!, currentPath, ctrl.text.trim());
      await onRefresh();
    }
  }

  void _openFileOptions(BuildContext context, Map<String, dynamic> item) {
    showGeneralDialog(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'File Options',
      barrierColor: Colors.black.withValues(alpha: 0.35),
      transitionDuration: const Duration(milliseconds: 260),
      pageBuilder: (ctx, anim, _) => FloatingActionMenuOverlay(
        animation: anim,
        title: item['name'] as String,
        options: [
          if (!api.isReadOnly)
            FamOption(
              label: 'Rename',
              icon: Icons.edit_outlined,
              onTap: () async {
                Navigator.pop(ctx);
                final ctrl = TextEditingController(text: item['name'] as String);
                final ok = await showDialog<bool>(
                  context: context,
                  builder: (d) => AlertDialog(
                    title: const Text('Rename'),
                    content: TextField(controller: ctrl, autofocus: true),
                    actions: [
                      TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
                      FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('Rename')),
                    ],
                  ),
                );
                if (ok == true && ctrl.text.trim().isNotEmpty) {
                  await api.renameItem(currentDrive!, item['relative_path'] as String, ctrl.text.trim());
                  await onRefresh();
                }
              },
            ),
          FamOption(
            label: 'Properties',
            icon: Icons.info_outline,
            onTap: () async {
              Navigator.pop(ctx);
              final props = await api.getProperties(currentDrive!, item['relative_path'] as String);
              if (!context.mounted) return;
              showDialog(
                context: context,
                builder: (d) => AlertDialog(
                  title: Text(props['name'] as String),
                  content: Text(
                    'Type: ${props['type']}\n'
                    'Size: ${AppFormatters.fmtBytes(props['size'] as int)}\n'
                    'Modified: ${props['modified_at']}\n'
                    'Created: ${props['created_at']}',
                  ),
                  actions: [FilledButton(onPressed: () => Navigator.pop(d), child: const Text('Close'))],
                ),
              );
            },
          ),
          if (!api.isReadOnly) ...[
            FamOption(
              label: 'Cut',
              icon: Icons.content_cut,
              onTap: () {
                Navigator.pop(ctx);
                onSetClipboard({
                  'drive': currentDrive!,
                  'path': item['relative_path'] as String,
                  'name': item['name'] as String,
                });
              },
            ),
            FamOption(
              label: 'Delete',
              icon: Icons.delete_outline,
              isDanger: true,
              onTap: () async {
                Navigator.pop(ctx);
                final name = item['name'] as String;
                final trashId = await api.deleteItem(currentDrive!, item['relative_path'] as String);
                await onAfterDeleteItem();
                if (context.mounted) {
                  showUndoTrashSnackBar(
                    context,
                    api: api,
                    trashId: trashId,
                    label: name,
                    onRestored: onAfterDeleteItem,
                  );
                }
              },
            ),
          ],
        ],
      ),
    );
  }
}
