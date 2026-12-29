import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../core/app_theme.dart';
import '../services/api_client.dart';

class DocumentsScreen extends StatefulWidget {
  final CloudApiClient api;
  final String? initialDrive;
  final String? initialPath;

  const DocumentsScreen({
    super.key,
    required this.api,
    this.initialDrive,
    this.initialPath,
  });

  @override
  State<DocumentsScreen> createState() => _DocumentsScreenState();
}

class _DocumentsScreenState extends State<DocumentsScreen> {
  List<Map<String, dynamic>> _drives = [];
  String? _selectedDrive;
  String _currentFolder = '';
  List<Map<String, dynamic>> _folders = [];
  List<Map<String, dynamic>> _files = [];
  bool _loadingTree = true;
  String? _treeError;

  // Editor state
  String? _openRelPath;
  String? _serverRevision;
  String _savedContent = '';
  final TextEditingController _editorCtrl = TextEditingController();
  bool _loadingDoc = false;
  bool _savingDoc = false;
  bool _isPreview = false;
  bool _hasUnsavedChanges = false;
  bool _recoveredDraft = false;

  @override
  void initState() {
    super.initState();
    _editorCtrl.addListener(_onEditorChanged);
    _init();
  }

  @override
  void dispose() {
    _editorCtrl.removeListener(_onEditorChanged);
    _editorCtrl.dispose();
    super.dispose();
  }

  String _draftKey(String drive, String relPath) =>
      'doc_draft_${widget.api.savedServerId}_${widget.api.profileId}_${drive}_$relPath';

  Future<void> _init() async {
    try {
      final list = await widget.api.getStorage();
      final online = list
          .map((e) => Map<String, dynamic>.from(e as Map))
          .where((d) => d['available'] == true)
          .toList();
      if (!mounted) return;
      String? chosen = widget.initialDrive;
      if (chosen == null || !online.any((d) => d['drive'] == chosen)) {
        chosen = online.isNotEmpty ? online.first['drive'] as String? : null;
      }
      setState(() {
        _drives = online;
        _selectedDrive = chosen;
      });
      if (chosen != null) {
        await _loadTree();
        if (widget.initialPath != null && widget.initialPath!.isNotEmpty) {
          await _openDocument(widget.initialPath!);
        }
      } else {
        setState(() => _loadingTree = false);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingTree = false;
        _treeError = '$e';
      });
    }
  }

  Future<void> _loadTree() async {
    final drive = _selectedDrive;
    if (drive == null) return;
    setState(() {
      _loadingTree = true;
      _treeError = null;
    });
    try {
      final res = await widget.api.getDocsTree(drive);
      if (!mounted) return;
      final items = (res['items'] as List<dynamic>? ?? [])
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      final folders = items.where((e) => e['is_dir'] == true).toList();
      final files = items.where((e) => e['is_dir'] != true).toList();
      setState(() {
        _folders = folders;
        _files = files;
        _loadingTree = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingTree = false;
        _treeError = '$e';
      });
    }
  }

  void _onEditorChanged() {
    if (_openRelPath == null) return;
    final changed = _editorCtrl.text != _savedContent;
    if (changed != _hasUnsavedChanges) {
      setState(() => _hasUnsavedChanges = changed);
    }
    _persistLocalDraft();
  }

  Future<void> _persistLocalDraft() async {
    final drive = _selectedDrive;
    final rel = _openRelPath;
    if (drive == null || rel == null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = _draftKey(drive, rel);
      if (_editorCtrl.text == _savedContent) {
        await prefs.remove(key);
      } else {
        await prefs.setString(key, _editorCtrl.text);
      }
    } catch (_) {}
  }

  Future<void> _clearLocalDraft(String drive, String relPath) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_draftKey(drive, relPath));
    } catch (_) {}
  }

  Future<void> _openDocument(String relPath) async {
    final drive = _selectedDrive;
    if (drive == null) return;
    setState(() {
      _loadingDoc = true;
      _openRelPath = relPath;
      _isPreview = false;
      _recoveredDraft = false;
    });
    try {
      final data = await widget.api.readDoc(drive, relPath);
      final content = (data['content'] as String?) ?? '';
      final rev = (data['revision'] as String?) ?? '';
      final prefs = await SharedPreferences.getInstance();
      final draft = prefs.getString(_draftKey(drive, relPath));
      if (!mounted) return;
      final useDraft = draft != null && draft != content;
      setState(() {
        _savedContent = content;
        _serverRevision = rev;
        _editorCtrl.text = useDraft ? draft : content;
        _hasUnsavedChanges = useDraft;
        _recoveredDraft = useDraft;
        _loadingDoc = false;
      });
      if (useDraft && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Text('Recovered unsaved local draft'),
            action: SnackBarAction(
              label: 'Discard Draft',
              onPressed: () async {
                await _clearLocalDraft(drive, relPath);
                if (!mounted) return;
                setState(() {
                  _editorCtrl.text = _savedContent;
                  _hasUnsavedChanges = false;
                  _recoveredDraft = false;
                });
              },
            ),
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingDoc = false;
        _openRelPath = null;
      });
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Open failed: $e')));
    }
  }

  Future<void> _saveDocument({bool force = false}) async {
    final drive = _selectedDrive;
    final rel = _openRelPath;
    if (drive == null || rel == null) return;
    setState(() => _savingDoc = true);
    try {
      final res = await widget.api.saveDoc(
        drive,
        rel,
        _editorCtrl.text,
        expectedRevision: force ? null : _serverRevision,
        force: force,
      );
      await _clearLocalDraft(drive, rel);
      if (!mounted) return;
      setState(() {
        _savedContent = _editorCtrl.text;
        _serverRevision = (res['revision'] as String?) ?? _serverRevision;
        _hasUnsavedChanges = false;
        _recoveredDraft = false;
        _savingDoc = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Saved')));
    } on DocRevisionConflictException catch (conflict) {
      if (!mounted) return;
      setState(() => _savingDoc = false);
      await _showConflictDialog(conflict);
    } catch (e) {
      if (!mounted) return;
      setState(() => _savingDoc = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Save failed: $e')));
    }
  }

  Future<void> _showConflictDialog(DocRevisionConflictException conflict) async {
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Revision Conflict'),
        content: const Text(
          'This document was modified on the server since you opened it. Choose how to resolve the conflict:',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, 'reload'), child: const Text('Reload Latest')),
          TextButton(onPressed: () => Navigator.pop(ctx, 'copy'), child: const Text('Save as Copy')),
          FilledButton(onPressed: () => Navigator.pop(ctx, 'overwrite'), child: const Text('Overwrite Server')),
        ],
      ),
    );
    if (!mounted || action == null) return;
    if (action == 'reload') {
      final drive = _selectedDrive;
      final rel = _openRelPath;
      if (drive != null && rel != null) {
        await _clearLocalDraft(drive, rel);
      }
      setState(() {
        _savedContent = conflict.currentContent;
        _serverRevision = conflict.currentRevision;
        _editorCtrl.text = conflict.currentContent;
        _hasUnsavedChanges = false;
        _recoveredDraft = false;
      });
    } else if (action == 'overwrite') {
      await _saveDocument(force: true);
    } else if (action == 'copy') {
      final drive = _selectedDrive;
      final rel = _openRelPath;
      if (drive == null || rel == null) return;
      final folder = rel.contains('/') ? rel.substring(0, rel.lastIndexOf('/')) : '';
      final fname = rel.contains('/') ? rel.substring(rel.lastIndexOf('/') + 1) : rel;
      final dot = fname.lastIndexOf('.');
      final ts = DateTime.now().millisecondsSinceEpoch;
      final copyName = dot > 0
          ? '${fname.substring(0, dot)}_copy_$ts${fname.substring(dot)}'
          : '${fname}_copy_$ts.md';
      try {
        final created = await widget.api.createDoc(drive, folder, copyName, content: _editorCtrl.text);
        await _clearLocalDraft(drive, rel);
        if (!mounted) return;
        await _loadTree();
        final newRel = (created['path'] as String?) ?? (folder.isEmpty ? copyName : '$folder/$copyName');
        await _openDocument(newRel);
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Copy failed: $e')));
        }
      }
    }
  }

  Future<void> _showHistorySheet() async {
    final drive = _selectedDrive;
    final rel = _openRelPath;
    if (drive == null || rel == null) return;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => FutureBuilder<List<Map<String, dynamic>>>(
        future: widget.api.getDocHistory(drive, rel),
        builder: (ctx, snap) {
          return SafeArea(
            child: SizedBox(
              height: MediaQuery.of(ctx).size.height * 0.55,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 14, 16, 8),
                    child: Text('Version History', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                  ),
                  const Divider(height: 1),
                  Expanded(
                    child: snap.connectionState == ConnectionState.waiting
                        ? const Center(child: CircularProgressIndicator())
                        : snap.hasError
                            ? Center(child: Text('Error: ${snap.error}'))
                            : (snap.data ?? []).isEmpty
                                ? const Center(child: Text('No previous revisions yet'))
                                : ListView.separated(
                                    itemCount: snap.data!.length,
                                    separatorBuilder: (_, _) => const Divider(height: 1),
                                    itemBuilder: (_, i) {
                                      final r = snap.data![i];
                                      final revId = r['revision_id'] as String? ?? '';
                                      final created = r['created_at'] as String? ?? '';
                                      final sz = (r['size_bytes'] as num?)?.toInt() ?? 0;
                                      return ListTile(
                                        leading: const Icon(Icons.history_rounded),
                                        title: Text(created.isNotEmpty ? created : revId),
                                        subtitle: Text('$sz bytes'),
                                        trailing: TextButton(
                                          onPressed: () async {
                                            Navigator.pop(ctx);
                                            try {
                                              await widget.api.restoreDocRevision(drive, rel, revId);
                                              await _clearLocalDraft(drive, rel);
                                              await _openDocument(rel);
                                              if (mounted) {
                                                ScaffoldMessenger.of(context).showSnackBar(
                                                  const SnackBar(content: Text('Revision restored')),
                                                );
                                              }
                                            } catch (e) {
                                              if (mounted) {
                                                ScaffoldMessenger.of(context).showSnackBar(
                                                  SnackBar(content: Text('Restore failed: $e')),
                                                );
                                              }
                                            }
                                          },
                                          child: const Text('Restore'),
                                        ),
                                      );
                                    },
                                  ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _createNewNote() async {
    final drive = _selectedDrive;
    if (drive == null) return;
    final ctrl = TextEditingController();
    String ext = '.md';
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: const Text('New Note / Document'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: ctrl,
                autofocus: true,
                decoration: const InputDecoration(hintText: 'Note title (e.g. meeting-notes)'),
              ),
              const SizedBox(height: 12),
              SegmentedButton<String>(
                segments: const [
                  ButtonSegment(value: '.md', label: Text('.md')),
                  ButtonSegment(value: '.txt', label: Text('.txt')),
                  ButtonSegment(value: '.json', label: Text('.json')),
                ],
                selected: {ext},
                onSelectionChanged: (s) => setDlg(() => ext = s.first),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
              child: const Text('Create'),
            ),
          ],
        ),
      ),
    );
    if (name == null || name.isEmpty) return;
    final filename = name.contains('.') ? name : '$name$ext';
    try {
      final created = await widget.api.createDoc(
        drive,
        _currentFolder,
        filename,
        content: ext == '.md' ? '# $name\n\n' : '',
      );
      await _loadTree();
      final newRel = (created['path'] as String?) ?? (_currentFolder.isEmpty ? filename : '$_currentFolder/$filename');
      await _openDocument(newRel);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Create failed: $e')));
      }
    }
  }

  Future<void> _createFolder() async {
    final drive = _selectedDrive;
    if (drive == null) return;
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('New Folder'),
        content: TextField(controller: ctrl, autofocus: true, decoration: const InputDecoration(hintText: 'Folder name')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text.trim()), child: const Text('Create')),
        ],
      ),
    );
    if (name == null || name.isEmpty) return;
    try {
      await widget.api.docsMkdir(drive, _currentFolder, name);
      await _loadTree();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Folder failed: $e')));
      }
    }
  }

  Future<void> _renameDoc(String relPath, String currentName) async {
    final drive = _selectedDrive;
    if (drive == null) return;
    final ctrl = TextEditingController(text: currentName);
    final newName = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Rename'),
        content: TextField(controller: ctrl, autofocus: true),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text.trim()), child: const Text('Rename')),
        ],
      ),
    );
    if (newName == null || newName.isEmpty || newName == currentName) return;
    try {
      await widget.api.docsRename(drive, relPath, newName);
      await _loadTree();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Rename failed: $e')));
      }
    }
  }

  Future<void> _deleteDoc(String relPath, String name) async {
    final drive = _selectedDrive;
    if (drive == null) return;
    try {
      final trashId = await widget.api.docsDelete(drive, relPath);
      await _clearLocalDraft(drive, relPath);
      if (_openRelPath == relPath && mounted) {
        setState(() => _openRelPath = null);
      }
      await _loadTree();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Moved "$name" to Recycle Bin'),
          action: trashId != null
              ? SnackBarAction(
                  label: 'Undo',
                  onPressed: () async {
                    try {
                      await widget.api.restoreTrash(trashId);
                      await _loadTree();
                    } catch (_) {}
                  },
                )
              : null,
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Delete failed: $e')));
      }
    }
  }

  void _insertMarkdown(String prefix, {String suffix = ''}) {
    final text = _editorCtrl.text;
    final sel = _editorCtrl.selection;
    final start = sel.isValid ? sel.start : text.length;
    final end = sel.isValid ? sel.end : text.length;
    final selected = text.substring(start, end);
    final replacement = '$prefix$selected$suffix';
    _editorCtrl.value = TextEditingValue(
      text: text.replaceRange(start, end, replacement),
      selection: TextSelection.collapsed(
        offset: start + prefix.length + selected.length + suffix.length,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_openRelPath != null) {
      return _buildEditorView(context);
    }
    return _buildBrowserView(context);
  }

  Widget _buildBrowserView(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final curFolders = _folders.where((f) {
      return (f['parent'] as String? ?? '') == _currentFolder;
    }).toList();
    final curFiles = _files.where((f) {
      return (f['parent'] as String? ?? '') == _currentFolder;
    }).toList();

    return Scaffold(
      appBar: AppBar(
        title: const Text('Documents & Notes', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
        actions: [
          if (_drives.length > 1)
            DropdownButton<String>(
              value: _selectedDrive,
              underline: const SizedBox.shrink(),
              items: _drives
                  .map((d) => DropdownMenuItem<String>(
                        value: d['drive'] as String,
                        child: Text(d['drive'] as String, style: const TextStyle(fontSize: 13)),
                      ))
                  .toList(),
              onChanged: (v) {
                setState(() {
                  _selectedDrive = v;
                  _currentFolder = '';
                });
                _loadTree();
              },
            ),
          IconButton(icon: const Icon(Icons.refresh), onPressed: _loadTree),
        ],
      ),
      floatingActionButton: widget.api.isReadOnly
          ? null
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                FloatingActionButton.small(
                  heroTag: 'doc_new_folder',
                  onPressed: _createFolder,
                  child: const Icon(Icons.create_new_folder_outlined),
                ),
                const SizedBox(height: 10),
                FloatingActionButton(
                  heroTag: 'doc_new_note',
                  onPressed: _createNewNote,
                  child: const Icon(Icons.note_add_outlined),
                ),
              ],
            ),
      body: Column(
        children: [
          if (_currentFolder.isNotEmpty)
            ListTile(
              dense: true,
              leading: const Icon(Icons.arrow_upward_rounded),
              title: Text('/$_currentFolder', style: const TextStyle(fontWeight: FontWeight.w600)),
              onTap: () {
                final idx = _currentFolder.lastIndexOf('/');
                setState(() => _currentFolder = idx >= 0 ? _currentFolder.substring(0, idx) : '');
              },
            ),
          Expanded(
            child: _loadingTree
                ? const Center(child: CircularProgressIndicator())
                : _treeError != null
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(_treeError!, textAlign: TextAlign.center),
                            const SizedBox(height: 8),
                            FilledButton(onPressed: _loadTree, child: const Text('Retry')),
                          ],
                        ),
                      )
                    : (curFolders.isEmpty && curFiles.isEmpty)
                        ? Center(
                            child: Text(
                              'No notes or documents here yet',
                              style: TextStyle(color: AppColors.mutedFg(isDark)),
                            ),
                          )
                        : ListView(
                            children: [
                              ...curFolders.map((f) {
                                final name = f['name'] as String? ?? '';
                                final rel = f['path'] as String? ?? '';
                                return ListTile(
                                  leading: const Icon(Icons.folder_rounded, color: Color(0xFFF59E0B)),
                                  title: Text(name),
                                  trailing: const Icon(Icons.chevron_right_rounded),
                                  onTap: () => setState(() => _currentFolder = rel),
                                );
                              }),
                              ...curFiles.map((f) {
                                final name = f['name'] as String? ?? '';
                                final rel = f['path'] as String? ?? '';
                                final ext = (f['ext'] as String? ?? '').toUpperCase();
                                return ListTile(
                                  leading: const Icon(Icons.description_outlined, color: AppColors.accent),
                                  title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
                                  subtitle: Text(ext, style: TextStyle(fontSize: 11, color: AppColors.mutedFg(isDark))),
                                  onTap: () => _openDocument(rel),
                                  trailing: widget.api.isReadOnly
                                      ? null
                                      : PopupMenuButton<String>(
                                          onSelected: (v) {
                                            if (v == 'rename') _renameDoc(rel, name);
                                            if (v == 'delete') _deleteDoc(rel, name);
                                          },
                                          itemBuilder: (_) => const [
                                            PopupMenuItem(value: 'rename', child: Text('Rename')),
                                            PopupMenuItem(value: 'delete', child: Text('Move to Trash')),
                                          ],
                                        ),
                                );
                              }),
                            ],
                          ),
          ),
        ],
      ),
    );
  }

  Widget _buildEditorView(BuildContext context) {
    final filename = _openRelPath!.split('/').last;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () => setState(() => _openRelPath = null),
        ),
        title: Row(
          children: [
            Flexible(child: Text(filename, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 15))),
            if (_hasUnsavedChanges)
              Container(
                margin: const EdgeInsets.only(left: 8),
                width: 8,
                height: 8,
                decoration: const BoxDecoration(color: Colors.amber, shape: BoxShape.circle),
              ),
          ],
        ),
        actions: [
          IconButton(
            icon: Icon(_isPreview ? Icons.edit_outlined : Icons.visibility_outlined),
            tooltip: _isPreview ? 'Edit' : 'Markdown Preview',
            onPressed: () => setState(() => _isPreview = !_isPreview),
          ),
          IconButton(
            icon: const Icon(Icons.history_rounded),
            tooltip: 'Version History',
            onPressed: _showHistorySheet,
          ),
          if (!widget.api.isReadOnly)
            IconButton(
              icon: _savingDoc
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.save_outlined),
              tooltip: 'Save',
              onPressed: _savingDoc ? null : () => _saveDocument(),
            ),
        ],
      ),
      body: _loadingDoc
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: [
                if (_recoveredDraft)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                    color: Colors.amber.withValues(alpha: 0.15),
                    child: const Text(
                      'Unsaved local draft active — tap Save to sync to server.',
                      style: TextStyle(fontSize: 12, color: Colors.amber),
                    ),
                  ),
                if (!_isPreview && !widget.api.isReadOnly)
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    child: Row(
                      children: [
                        _fmtBtn('H1', () => _insertMarkdown('# ')),
                        _fmtBtn('B', () => _insertMarkdown('**', suffix: '**')),
                        _fmtBtn('I', () => _insertMarkdown('*', suffix: '*')),
                        _fmtBtn('List', () => _insertMarkdown('- ')),
                        _fmtBtn('Code', () => _insertMarkdown('```\n', suffix: '\n```')),
                        _fmtBtn('Checklist', () => _insertMarkdown('- [ ] ')),
                      ],
                    ),
                  ),
                const Divider(height: 1),
                Expanded(
                  child: _isPreview
                      ? _MarkdownPreview(text: _editorCtrl.text, isDark: isDark)
                      : Padding(
                          padding: const EdgeInsets.all(14),
                          child: TextField(
                            controller: _editorCtrl,
                            readOnly: widget.api.isReadOnly,
                            maxLines: null,
                            expands: true,
                            textAlignVertical: TextAlignVertical.top,
                            style: const TextStyle(fontFamily: 'monospace', fontSize: 14, height: 1.5),
                            decoration: const InputDecoration(
                              border: InputBorder.none,
                              hintText: 'Start writing...',
                            ),
                          ),
                        ),
                ),
              ],
            ),
    );
  }

  Widget _fmtBtn(String label, VoidCallback onTap) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: OutlinedButton(
        onPressed: onTap,
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(44, 32),
          padding: const EdgeInsets.symmetric(horizontal: 10),
        ),
        child: Text(label, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
      ),
    );
  }
}

class _MarkdownPreview extends StatelessWidget {
  final String text;
  final bool isDark;

  const _MarkdownPreview({required this.text, required this.isDark});

  @override
  Widget build(BuildContext context) {
    final lines = text.split('\n');
    final widgets = <Widget>[];
    bool inCode = false;
    final codeBuf = StringBuffer();

    for (final line in lines) {
      if (line.trim().startsWith('```')) {
        if (inCode) {
          widgets.add(
            Container(
              width: double.infinity,
              margin: const EdgeInsets.symmetric(vertical: 6),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppColors.mutedBg(isDark),
                borderRadius: BorderRadius.circular(10),
              ),
              child: SelectableText(
                codeBuf.toString().trimRight(),
                style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
              ),
            ),
          );
          codeBuf.clear();
          inCode = false;
        } else {
          inCode = true;
        }
        continue;
      }
      if (inCode) {
        codeBuf.writeln(line);
        continue;
      }
      if (line.startsWith('### ')) {
        widgets.add(Padding(
          padding: const EdgeInsets.only(top: 10, bottom: 4),
          child: Text(line.substring(4), style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
        ));
      } else if (line.startsWith('## ')) {
        widgets.add(Padding(
          padding: const EdgeInsets.only(top: 12, bottom: 4),
          child: Text(line.substring(3), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
        ));
      } else if (line.startsWith('# ')) {
        widgets.add(Padding(
          padding: const EdgeInsets.only(top: 14, bottom: 6),
          child: Text(line.substring(2), style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800)),
        ));
      } else if (line.startsWith('> ')) {
        widgets.add(Container(
          margin: const EdgeInsets.symmetric(vertical: 4),
          padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
          decoration: const BoxDecoration(
            border: Border(left: BorderSide(color: AppColors.accent, width: 3)),
          ),
          child: Text(line.substring(2), style: TextStyle(color: AppColors.mutedFg(isDark), fontStyle: FontStyle.italic)),
        ));
      } else if (line.startsWith('- [x] ') || line.startsWith('- [X] ')) {
        widgets.add(Row(
          children: [
            const Icon(Icons.check_box_rounded, size: 18, color: AppColors.green),
            const SizedBox(width: 8),
            Expanded(child: Text(line.substring(6))),
          ],
        ));
      } else if (line.startsWith('- [ ] ')) {
        widgets.add(Row(
          children: [
            Icon(Icons.check_box_outline_blank_rounded, size: 18, color: AppColors.mutedFg(isDark)),
            const SizedBox(width: 8),
            Expanded(child: Text(line.substring(6))),
          ],
        ));
      } else if (line.startsWith('- ') || line.startsWith('* ')) {
        widgets.add(Padding(
          padding: const EdgeInsets.only(left: 8, top: 2, bottom: 2),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('• '),
              Expanded(child: _renderInline(line.substring(2))),
            ],
          ),
        ));
      } else if (line.trim().isEmpty) {
        widgets.add(const SizedBox(height: 8));
      } else {
        widgets.add(Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: _renderInline(line),
        ));
      }
    }

    return ListView(
      padding: const EdgeInsets.all(16),
      children: widgets,
    );
  }

  Widget _renderInline(String raw) {
    final spans = <InlineSpan>[];
    final reg = RegExp(r'(\*\*[^*]+\*\*|\*[^*]+\*|`[^`]+`)');
    int last = 0;
    for (final m in reg.allMatches(raw)) {
      if (m.start > last) {
        spans.add(TextSpan(text: raw.substring(last, m.start)));
      }
      final tok = m.group(0)!;
      if (tok.startsWith('**') && tok.endsWith('**')) {
        spans.add(TextSpan(text: tok.substring(2, tok.length - 2), style: const TextStyle(fontWeight: FontWeight.w700)));
      } else if (tok.startsWith('*') && tok.endsWith('*')) {
        spans.add(TextSpan(text: tok.substring(1, tok.length - 1), style: const TextStyle(fontStyle: FontStyle.italic)));
      } else if (tok.startsWith('`') && tok.endsWith('`')) {
        spans.add(TextSpan(
          text: tok.substring(1, tok.length - 1),
          style: TextStyle(fontFamily: 'monospace', backgroundColor: AppColors.mutedBg(isDark)),
        ));
      }
      last = m.end;
    }
    if (last < raw.length) {
      spans.add(TextSpan(text: raw.substring(last)));
    }
    return Text.rich(TextSpan(children: spans, style: const TextStyle(fontSize: 15, height: 1.5)));
  }
}
