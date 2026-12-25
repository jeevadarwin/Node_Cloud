import 'package:cached_network_image/cached_network_image.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import '../services/api_client.dart';

class DocumentsScreen extends StatefulWidget {
  final CloudApiClient api;
  final String? activeDrive;

  const DocumentsScreen({
    super.key,
    required this.api,
    this.activeDrive,
  });

  @override
  State<DocumentsScreen> createState() => _DocumentsScreenState();
}

class _DocumentsScreenState extends State<DocumentsScreen> {
  List<Map<String, dynamic>> _drives = [];
  String? _selectedDrive;
  List<Map<String, dynamic>> _items = [];
  final Set<String> _expandedFolders = {};
  String _selectedFolder = '';
  bool _loadingTree = true;
  bool _uploading = false;
  double _uploadProgress = 0.0;

  Map<String, dynamic>? _activeDocMeta;
  Map<String, dynamic>? _activeDocContent;
  bool _loadingDoc = false;
  bool _editing = false;
  bool _dirty = false;
  final TextEditingController _editorCtrl = TextEditingController();
  final TextEditingController _searchCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _selectedDrive = widget.activeDrive;
    _init();
  }

  @override
  void dispose() {
    _editorCtrl.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _init() async {
    try {
      final drives = await widget.api.getStorage();
      if (!mounted) return;
      final list = drives.map((e) => Map<String, dynamic>.from(e as Map)).toList();
      setState(() {
        _drives = list;
        if (_selectedDrive == null && list.isNotEmpty) {
          final avail = list.firstWhere((d) => d['available'] == true, orElse: () => list.first);
          _selectedDrive = avail['drive'] as String?;
        }
      });
    } catch (_) {}
    await _loadTree();
  }

  Future<void> _loadTree() async {
    if (_selectedDrive == null) {
      if (mounted) setState(() => _loadingTree = false);
      return;
    }
    setState(() => _loadingTree = true);
    try {
      final data = await widget.api.getDocsTree(_selectedDrive!);
      if (!mounted) return;
      final raw = (data['items'] as List<dynamic>? ?? [])
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      setState(() {
        _items = raw;
        _loadingTree = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() => _loadingTree = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Load failed: $e')));
      }
    }
  }

  Future<void> _openDoc(Map<String, dynamic> item) async {
    if (_selectedDrive == null) return;
    setState(() {
      _activeDocMeta = item;
      _loadingDoc = true;
      _editing = false;
      _dirty = false;
    });
    try {
      final content = await widget.api.getDocContent(_selectedDrive!, item['path'] as String);
      if (!mounted) return;
      setState(() {
        _activeDocContent = content;
        _editorCtrl.text = (content['content'] as String?) ?? '';
        _loadingDoc = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() => _loadingDoc = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Open failed: $e')));
      }
    }
  }

  Future<void> _saveDoc() async {
    if (_selectedDrive == null || _activeDocMeta == null) return;
    try {
      await widget.api.saveDocContent(
        _selectedDrive!,
        _activeDocMeta!['path'] as String,
        _editorCtrl.text,
      );
      if (!mounted) return;
      setState(() {
        _dirty = false;
        _activeDocContent?['content'] = _editorCtrl.text;
      });
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Saved')));
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Save failed: $e')));
      }
    }
  }

  Future<void> _createFolder() async {
    if (_selectedDrive == null) return;
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF141417),
        title: const Text('New Folder', style: TextStyle(color: Colors.white, fontSize: 16)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          style: const TextStyle(color: Colors.white),
          decoration: InputDecoration(
            hintText: _selectedFolder.isEmpty ? 'Folder name' : 'Inside $_selectedFolder',
            hintStyle: const TextStyle(color: Colors.white54),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Create')),
        ],
      ),
    );
    if (ok == true && ctrl.text.trim().isNotEmpty) {
      await widget.api.createDocFolder(_selectedDrive!, _selectedFolder, ctrl.text.trim());
      if (_selectedFolder.isNotEmpty) _expandedFolders.add(_selectedFolder);
      await _loadTree();
    }
  }

  Future<void> _createNote() async {
    if (_selectedDrive == null) return;
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF141417),
        title: const Text('New Note / Document', style: TextStyle(color: Colors.white, fontSize: 16)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          style: const TextStyle(color: Colors.white),
          decoration: InputDecoration(
            hintText: 'e.g. notes.md or script.py',
            hintStyle: const TextStyle(color: Colors.white54),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Create')),
        ],
      ),
    );
    if (ok == true && ctrl.text.trim().isNotEmpty) {
      final res = await widget.api.createDocFile(
        _selectedDrive!,
        _selectedFolder,
        ctrl.text.trim(),
        '# ${ctrl.text.trim().replaceAll(RegExp(r'\.[^.]+$'), '')}\n\n',
      );
      if (_selectedFolder.isNotEmpty) _expandedFolders.add(_selectedFolder);
      await _loadTree();
      final created = _items.cast<Map<String, dynamic>?>().firstWhere(
            (it) => it?['path'] == res['path'],
            orElse: () => null,
          );
      if (created != null) {
        await _openDoc(created);
        setState(() => _editing = true);
      }
    }
  }

  Future<void> _uploadDocs() async {
    if (_selectedDrive == null) return;
    final files = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['pdf', 'md', 'txt', 'py', 'docx', 'doc', 'pptx', 'ppt', 'epub', 'json', 'csv'],
    );
    if (files.isEmpty) return;
    setState(() {
      _uploading = true;
      _uploadProgress = 0.0;
    });
    try {
      await widget.api.uploadDocFiles(
        _selectedDrive!,
        _selectedFolder,
        files,
        onProgress: (sent, total) {
          if (!mounted || total <= 0) return;
          setState(() => _uploadProgress = (sent / total).clamp(0.0, 1.0));
        },
      );
      await _loadTree();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Uploaded ${files.length} document(s)')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Upload failed: $e')));
      }
    } finally {
      if (mounted) {
        setState(() {
          _uploading = false;
          _uploadProgress = 0.0;
        });
      }
    }
  }

  Future<void> _renameItem(Map<String, dynamic> item) async {
    if (_selectedDrive == null) return;
    final ctrl = TextEditingController(text: item['name'] as String? ?? '');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF141417),
        title: const Text('Rename', style: TextStyle(color: Colors.white, fontSize: 16)),
        content: TextField(controller: ctrl, autofocus: true, style: const TextStyle(color: Colors.white)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Rename')),
        ],
      ),
    );
    if (ok == true && ctrl.text.trim().isNotEmpty) {
      await widget.api.renameDocItem(_selectedDrive!, item['path'] as String, ctrl.text.trim());
      await _loadTree();
    }
  }

  Future<void> _moveItem(Map<String, dynamic> item) async {
    if (_selectedDrive == null) return;
    final folders = [''] +
        _items
            .where((e) => e['is_dir'] == true && e['path'] != item['path'])
            .map((e) => e['path'] as String)
            .toList();
    final dst = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: const Color(0xFF141417),
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const Padding(
              padding: EdgeInsets.all(14),
              child: Text('Move to Folder', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
            ),
            ...folders.map((f) => ListTile(
                  leading: const Icon(Icons.folder, color: Color(0xFFA78BFA)),
                  title: Text(f.isEmpty ? '/ (Vault Root)' : '/$f', style: const TextStyle(color: Colors.white)),
                  onTap: () => Navigator.pop(ctx, f),
                )),
          ],
        ),
      ),
    );
    if (dst != null) {
      await widget.api.moveDocItem(_selectedDrive!, item['path'] as String, dst);
      await _loadTree();
    }
  }

  Future<void> _deleteItem(Map<String, dynamic> item) async {
    if (_selectedDrive == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF141417),
        title: const Text('Delete?', style: TextStyle(color: Colors.white)),
        content: Text('Delete "${item['name']}"?', style: const TextStyle(color: Colors.white70)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await widget.api.deleteDocItem(_selectedDrive!, item['path'] as String);
      if (_activeDocMeta?['path'] == item['path']) {
        setState(() {
          _activeDocMeta = null;
          _activeDocContent = null;
        });
      }
      await _loadTree();
    }
  }

  IconData _docIcon(String ext) {
    switch (ext) {
      case 'pdf':
        return Icons.picture_as_pdf;
      case 'md':
        return Icons.article;
      case 'py':
        return Icons.code;
      case 'doc':
      case 'docx':
        return Icons.description;
      case 'ppt':
      case 'pptx':
        return Icons.slideshow;
      default:
        return Icons.text_snippet;
    }
  }

  Color _docColor(String ext) {
    switch (ext) {
      case 'pdf':
        return const Color(0xFFF87171);
      case 'md':
        return const Color(0xFFA78BFA);
      case 'py':
        return const Color(0xFF4ADE80);
      case 'doc':
      case 'docx':
        return const Color(0xFF38BDF8);
      case 'ppt':
      case 'pptx':
        return const Color(0xFFFBBF24);
      default:
        return Colors.white70;
    }
  }

  List<Widget> _buildTreeNodes(String parent, int depth) {
    final q = _searchCtrl.text.trim().toLowerCase();
    final children = _items.where((it) {
      if (q.isNotEmpty) {
        return it['is_dir'] != true && (it['name'] as String).toLowerCase().contains(q);
      }
      return (it['parent'] as String? ?? '') == parent;
    }).toList();

    if (q.isNotEmpty && depth > 0) return const [];

    final widgets = <Widget>[];
    for (final it in children) {
      final isDir = it['is_dir'] == true;
      final path = it['path'] as String;
      final name = it['name'] as String;
      final ext = (it['ext'] as String?) ?? '';
      final expanded = _expandedFolders.contains(path);
      final isSelected = isDir ? _selectedFolder == path : _activeDocMeta?['path'] == path;

      widgets.add(
        InkWell(
          onTap: () {
            if (isDir) {
              setState(() {
                _selectedFolder = path;
                if (expanded) {
                  _expandedFolders.remove(path);
                } else {
                  _expandedFolders.add(path);
                }
              });
            } else {
              _openDoc(it);
            }
          },
          child: Container(
            padding: EdgeInsets.fromLTRB(10.0 + depth * 14.0, 7, 6, 7),
            decoration: BoxDecoration(
              color: isSelected ? const Color(0xFFA78BFA).withValues(alpha: 0.16) : Colors.transparent,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              children: [
                if (isDir)
                  Icon(
                    expanded ? Icons.keyboard_arrow_down : Icons.keyboard_arrow_right,
                    size: 16,
                    color: Colors.white54,
                  )
                else
                  const SizedBox(width: 16),
                const SizedBox(width: 4),
                Icon(
                  isDir ? Icons.folder : _docIcon(ext),
                  size: 16,
                  color: isDir ? const Color(0xFFA78BFA) : _docColor(ext),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: isSelected ? Colors.white : Colors.white70,
                      fontSize: 13,
                      fontWeight: isSelected ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ),
                PopupMenuButton<String>(
                  icon: const Icon(Icons.more_horiz, size: 16, color: Colors.white38),
                  color: const Color(0xFF1E1E24),
                  onSelected: (v) {
                    if (v == 'rename') _renameItem(it);
                    if (v == 'move') _moveItem(it);
                    if (v == 'delete') _deleteItem(it);
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 'rename', child: Text('Rename', style: TextStyle(color: Colors.white))),
                    PopupMenuItem(value: 'move', child: Text('Move to Folder', style: TextStyle(color: Colors.white))),
                    PopupMenuItem(value: 'delete', child: Text('Delete', style: TextStyle(color: Colors.redAccent))),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
      if (isDir && expanded && q.isEmpty) {
        widgets.addAll(_buildTreeNodes(path, depth + 1));
      }
    }
    return widgets;
  }

  Widget _buildSidebar() {
    return Container(
      color: const Color(0xFF101014),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 6),
            child: Row(
              children: [
                Expanded(
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      value: _selectedDrive,
                      dropdownColor: const Color(0xFF18181D),
                      style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600),
                      items: _drives
                          .where((d) => d['available'] == true)
                          .map((d) => DropdownMenuItem<String>(
                                value: d['drive'] as String,
                                child: Text('${d['drive']} Vault'),
                              ))
                          .toList(),
                      onChanged: (v) {
                        setState(() {
                          _selectedDrive = v;
                          _selectedFolder = '';
                          _activeDocMeta = null;
                          _activeDocContent = null;
                        });
                        _loadTree();
                      },
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'New Folder',
                  icon: const Icon(Icons.create_new_folder_outlined, size: 19, color: Color(0xFFA78BFA)),
                  onPressed: _createFolder,
                ),
                IconButton(
                  tooltip: 'New Note (.md)',
                  icon: const Icon(Icons.note_add_outlined, size: 19, color: Color(0xFF38BDF8)),
                  onPressed: _createNote,
                ),
                IconButton(
                  tooltip: 'Upload Documents',
                  icon: const Icon(Icons.upload_file, size: 19, color: Color(0xFF4ADE80)),
                  onPressed: _uploading ? null : _uploadDocs,
                ),
              ],
            ),
          ),
          if (_uploading)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Uploading... ${(_uploadProgress * 100).toStringAsFixed(0)}%',
                    style: const TextStyle(color: Color(0xFF38BDF8), fontSize: 11),
                  ),
                  const SizedBox(height: 4),
                  LinearProgressIndicator(value: _uploadProgress > 0 ? _uploadProgress : null),
                ],
              ),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: TextField(
              controller: _searchCtrl,
              onChanged: (_) => setState(() {}),
              style: const TextStyle(color: Colors.white, fontSize: 13),
              decoration: InputDecoration(
                hintText: 'Filter vault...',
                hintStyle: const TextStyle(color: Colors.white38, fontSize: 12),
                prefixIcon: const Icon(Icons.search, size: 16, color: Colors.white38),
                isDense: true,
                filled: true,
                fillColor: const Color(0xFF18181D),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
              ),
            ),
          ),
          if (_selectedFolder.isNotEmpty)
            InkWell(
              onTap: () => setState(() => _selectedFolder = ''),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                child: Row(
                  children: [
                    const Icon(Icons.folder_open, size: 13, color: Color(0xFFA78BFA)),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'Target: /$_selectedFolder (tap to reset)',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Color(0xFFA78BFA), fontSize: 11),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          const Divider(height: 1, color: Colors.white10),
          Expanded(
            child: _loadingTree
                ? const Center(child: CircularProgressIndicator())
                : _items.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(20),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(Icons.folder_copy_outlined, size: 36, color: Colors.white24),
                              const SizedBox(height: 8),
                              const Text(
                                'Documents Vault is empty',
                                style: TextStyle(color: Colors.white54, fontSize: 13),
                              ),
                              const SizedBox(height: 10),
                              FilledButton.icon(
                                onPressed: _createNote,
                                icon: const Icon(Icons.add, size: 16),
                                label: const Text('Create First Note'),
                              ),
                            ],
                          ),
                        ),
                      )
                    : ListView(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                        children: _buildTreeNodes('', 0),
                      ),
          ),
        ],
      ),
    );
  }

  Widget _buildViewerPane(bool isCompact) {
    if (_activeDocMeta == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.auto_stories_outlined, size: 48, color: const Color(0xFFA78BFA).withValues(alpha: 0.6)),
            const SizedBox(height: 12),
            const Text('Select a document from the vault', style: TextStyle(color: Colors.white70, fontSize: 15, fontWeight: FontWeight.w600)),
            const SizedBox(height: 6),
            const Text('Supports PDF, Word (.docx), PowerPoint (.pptx), Markdown, Python, TXT', style: TextStyle(color: Colors.white38, fontSize: 12)),
          ],
        ),
      );
    }

    if (_loadingDoc) {
      return const Center(child: CircularProgressIndicator());
    }

    final meta = _activeDocMeta!;
    final doc = _activeDocContent ?? {};
    final kind = (doc['kind'] as String?) ?? 'text';
    final editable = doc['editable'] == true;
    final path = meta['path'] as String;

    return Column(
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: const BoxDecoration(
            color: Color(0xFF101014),
            border: Border(bottom: BorderSide(color: Colors.white10)),
          ),
          child: Row(
            children: [
              if (isCompact)
                IconButton(
                  icon: const Icon(Icons.arrow_back, color: Colors.white),
                  onPressed: () => setState(() {
                    _activeDocMeta = null;
                    _activeDocContent = null;
                  }),
                ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      meta['name'] as String? ?? '',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w700),
                    ),
                    Text(
                      '/$path',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white38, fontSize: 11),
                    ),
                  ],
                ),
              ),
              if (editable) ...[
                TextButton.icon(
                  onPressed: () => setState(() => _editing = !_editing),
                  icon: Icon(_editing ? Icons.visibility : Icons.edit, size: 16),
                  label: Text(_editing ? 'Preview' : 'Edit'),
                ),
                if (_editing || _dirty)
                  FilledButton.icon(
                    onPressed: _saveDoc,
                    icon: const Icon(Icons.save, size: 16),
                    label: const Text('Save'),
                  ),
              ],
            ],
          ),
        ),
        Expanded(
          child: kind == 'pdf'
              ? _buildPdfPagesViewer(path, (doc['page_count'] as num?)?.toInt() ?? 0)
              : _editing && editable
                  ? Padding(
                      padding: const EdgeInsets.all(14),
                      child: TextField(
                        controller: _editorCtrl,
                        maxLines: null,
                        expands: true,
                        onChanged: (_) {
                          if (!_dirty) setState(() => _dirty = true);
                        },
                        style: const TextStyle(
                          color: Colors.white,
                          fontFamily: 'monospace',
                          fontSize: 14,
                          height: 1.5,
                        ),
                        decoration: const InputDecoration(border: InputBorder.none),
                      ),
                    )
                  : SingleChildScrollView(
                      padding: const EdgeInsets.all(18),
                      child: SelectableText(
                        (doc['content'] as String?) ?? '',
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.9),
                          fontFamily: (meta['ext'] == 'py' || meta['ext'] == 'json') ? 'monospace' : null,
                          fontSize: 14,
                          height: 1.6,
                        ),
                      ),
                    ),
        ),
      ],
    );
  }

  Widget _buildPdfPagesViewer(String path, int pageCount) {
    if (pageCount <= 0) {
      return const Center(
        child: Text('Unable to render PDF pages (PyMuPDF missing or empty PDF)', style: TextStyle(color: Colors.white54)),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.all(14),
      itemCount: pageCount,
      itemBuilder: (_, idx) {
        return Container(
          margin: const EdgeInsets.only(bottom: 14),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(10),
          ),
          clipBehavior: Clip.antiAlias,
          child: CachedNetworkImage(
            imageUrl: widget.api.docPdfPageUrl(_selectedDrive!, path, idx),
            fit: BoxFit.contain,
            placeholder: (_, _) => const SizedBox(
              height: 240,
              child: Center(child: CircularProgressIndicator()),
            ),
            errorWidget: (_, _, _) => const SizedBox(
              height: 120,
              child: Center(child: Text('Failed to load page', style: TextStyle(color: Colors.black54))),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final isWide = MediaQuery.sizeOf(context).width >= 820;
    return Scaffold(
      backgroundColor: const Color(0xFF09090B),
      appBar: AppBar(
        backgroundColor: const Color(0xFF101014),
        foregroundColor: Colors.white,
        title: const Text('Documents Vault', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
        actions: [
          IconButton(icon: const Icon(Icons.refresh, size: 20), onPressed: _loadTree),
        ],
      ),
      body: isWide
          ? Row(
              children: [
                SizedBox(width: 300, child: _buildSidebar()),
                const VerticalDivider(width: 1, color: Colors.white10),
                Expanded(child: _buildViewerPane(false)),
              ],
            )
          : (_activeDocMeta == null ? _buildSidebar() : _buildViewerPane(true)),
    );
  }
}
