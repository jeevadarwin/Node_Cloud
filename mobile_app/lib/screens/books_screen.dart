import 'dart:async';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/api_client.dart';
import '../services/audio_controller.dart';

class BooksScreen extends StatefulWidget {
  final CloudApiClient api;
  final AudioController audio;
  final String? activeDrive;

  const BooksScreen({
    super.key,
    required this.api,
    required this.audio,
    this.activeDrive,
  });

  @override
  State<BooksScreen> createState() => _BooksScreenState();
}

class _BooksScreenState extends State<BooksScreen> {
  Map<String, dynamic>? _status;
  List<dynamic> _items = [];
  List<dynamic> _continueListening = [];
  List<Map<String, dynamic>> _drives = [];
  String? _selectedDrive;
  String _query = '';
  bool _loading = true;
  bool _uploading = false;
  double _uploadProgress = 0.0;
  String _uploadLabel = '';

  @override
  void initState() {
    super.initState();
    _selectedDrive = widget.activeDrive;
    _init();
  }

  Future<void> _init() async {
    await _loadStatus();
    await _loadBooks();
  }

  Future<void> _loadStatus() async {
    try {
      final st = await widget.api.getBooksStatus();
      if (!mounted) return;
      final drives = (st['drives'] as List<dynamic>? ?? [])
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      setState(() {
        _status = st;
        _drives = drives;
        if (_selectedDrive == null && drives.isNotEmpty) {
          final avail = drives.firstWhere((d) => d['available'] == true, orElse: () => drives.first);
          _selectedDrive = avail['drive'] as String?;
        }
      });
    } catch (_) {}
  }

  Future<void> _loadBooks() async {
    try {
      final data = await widget.api.getBooks(q: _query);
      if (!mounted) return;
      setState(() {
        _items = (data['items'] as List<dynamic>?) ?? [];
        _continueListening = (data['continue_listening'] as List<dynamic>?) ?? [];
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _uploadBook() async {
    if (_selectedDrive == null) return;
    final files = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['epub', 'pdf', 'txt', 'md', 'py', 'docx', 'doc', 'pptx', 'ppt'],
    );
    if (files.isEmpty) return;
    setState(() {
      _uploading = true;
      _uploadProgress = 0.0;
      _uploadLabel = files.length == 1 ? files.first.name : '${files.length} books';
    });
    try {
      await widget.api.uploadBookFiles(
        _selectedDrive!,
        files,
        onProgress: (sent, total) {
          if (!mounted || total <= 0) return;
          setState(() => _uploadProgress = (sent / total).clamp(0.0, 1.0));
        },
      );
      await _loadBooks();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Uploaded ${files.length} book(s)')),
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
          _uploadLabel = '';
        });
      }
    }
  }

  Color _statusColor(String status) {
    switch (status) {
      case 'ready':
        return const Color(0xFF4ADE80);
      case 'converting':
      case 'queued':
        return const Color(0xFF38BDF8);
      case 'failed':
        return Colors.redAccent;
      default:
        return Colors.white60;
    }
  }

  Future<void> _showHddBookPicker() async {
    if (_drives.isEmpty) return;
    String pickerDrive = _selectedDrive ?? (_drives.first['drive'] as String);
    String currentPath = '';
    List<dynamic> entries = [];
    bool loading = true;
    String? errorMsg;

    Future<void> loadDir(StateSetter setModalState) async {
      setModalState(() {
        loading = true;
        errorMsg = null;
      });
      try {
        final raw = await widget.api.getFiles(pickerDrive, currentPath);
        final filtered = raw.where((e) {
          final m = e as Map<String, dynamic>;
          if (m['is_dir'] == true) return true;
          final name = (m['name'] as String? ?? '').toLowerCase();
          return const ['.pdf', '.epub', '.txt', '.md', '.py', '.docx', '.doc', '.pptx', '.ppt']
              .any((ext) => name.endsWith(ext));
        }).toList();
        setModalState(() {
          entries = filtered;
          loading = false;
        });
      } catch (e) {
        setModalState(() {
          errorMsg = e.toString();
          loading = false;
        });
      }
    }

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF141417),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
      builder: (ctx) {
        bool initialized = false;
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            if (!initialized) {
              initialized = true;
              Future.microtask(() => loadDir(setModalState));
            }
            return SafeArea(
              child: SizedBox(
                height: MediaQuery.of(ctx).size.height * 0.72,
                child: Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 14, 12, 8),
                      child: Row(
                        children: [
                          if (currentPath.isNotEmpty)
                            IconButton(
                              icon: const Icon(Icons.arrow_back, color: Colors.white),
                              onPressed: () {
                                final parts = currentPath.split('/')..removeLast();
                                currentPath = parts.join('/');
                                loadDir(setModalState);
                              },
                            ),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'Select Document / Book from HDD',
                                  style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w700),
                                ),
                                Text(
                                  currentPath.isEmpty ? '$pickerDrive:/' : '$pickerDrive:/$currentPath',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(color: Colors.white54, fontSize: 12),
                                ),
                              ],
                            ),
                          ),
                          DropdownButton<String>(
                            value: pickerDrive,
                            dropdownColor: const Color(0xFF1E1E24),
                            style: const TextStyle(color: Colors.white, fontSize: 13),
                            underline: const SizedBox.shrink(),
                            items: _drives
                                .where((d) => d['available'] == true)
                                .map((d) => DropdownMenuItem<String>(
                                      value: d['drive'] as String,
                                      child: Text(d['drive'] as String),
                                    ))
                                .toList(),
                            onChanged: (v) {
                              if (v == null) return;
                              pickerDrive = v;
                              currentPath = '';
                              loadDir(setModalState);
                            },
                          ),
                        ],
                      ),
                    ),
                    const Divider(height: 1, color: Colors.white12),
                    Expanded(
                      child: loading
                          ? const Center(child: CircularProgressIndicator())
                          : errorMsg != null
                              ? Center(child: Text(errorMsg!, style: const TextStyle(color: Colors.redAccent)))
                              : entries.isEmpty
                                  ? const Center(
                                      child: Text('No folders or supported documents here', style: TextStyle(color: Colors.white54)),
                                    )
                                  : ListView.builder(
                                      itemCount: entries.length,
                                      itemBuilder: (_, i) {
                                        final item = entries[i] as Map<String, dynamic>;
                                        final isDir = item['is_dir'] == true;
                                        final name = item['name'] as String? ?? '';
                                        final path = item['path'] as String? ?? name;
                                        return ListTile(
                                          leading: Icon(
                                            isDir ? Icons.folder : Icons.picture_as_pdf,
                                            color: isDir ? const Color(0xFF38BDF8) : const Color(0xFF4ADE80),
                                          ),
                                          title: Text(name, style: const TextStyle(color: Colors.white, fontSize: 14)),
                                          subtitle: isDir
                                              ? null
                                              : Text(
                                                  'Tap to add to Books',
                                                  style: const TextStyle(color: Colors.white54, fontSize: 11),
                                                ),
                                          onTap: () async {
                                            if (isDir) {
                                              currentPath = path;
                                              loadDir(setModalState);
                                            } else {
                                              Navigator.pop(ctx);
                                              setState(() => _uploading = true);
                                              try {
                                                await widget.api.importBookFromHdd(pickerDrive, path);
                                                await _loadBooks();
                                                if (mounted) {
                                                  ScaffoldMessenger.of(context).showSnackBar(
                                                    SnackBar(content: Text('Added "$name" from $pickerDrive')),
                                                  );
                                                }
                                              } catch (e) {
                                                if (mounted) {
                                                  ScaffoldMessenger.of(context).showSnackBar(
                                                    SnackBar(content: Text('Import failed: $e')),
                                                  );
                                                }
                                              } finally {
                                                if (mounted) setState(() => _uploading = false);
                                              }
                                            }
                                          },
                                        );
                                      },
                                    ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final audiblezOk = _status?['audiblez_available'] == true;
    final espeakOk = _status?['espeak_available'] == true;
    final missingDeps = _status != null && (!audiblezOk || !espeakOk);
    final installCmds = (_status?['install_commands'] as Map<String, dynamic>?) ?? {};

    return Scaffold(
      backgroundColor: const Color(0xFF09090B),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        foregroundColor: Colors.white,
        title: Text('Books • ${_items.length}', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh, size: 20),
            onPressed: () async {
              await widget.api.scanBooks();
              await _loadBooks();
            },
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1180),
                child: RefreshIndicator(
              onRefresh: _loadBooks,
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                children: [
                  if (missingDeps)
                    Container(
                      margin: const EdgeInsets.only(bottom: 12),
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.amber.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: Colors.amber.withValues(alpha: 0.4)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('Missing PC Dependencies', style: TextStyle(color: Colors.amber, fontWeight: FontWeight.w700, fontSize: 13)),
                          const SizedBox(height: 6),
                          if (!audiblezOk && installCmds['audiblez'] != null)
                            _cmdChip(installCmds['audiblez'] as String),
                          if (!espeakOk && installCmds['espeak'] != null)
                            _cmdChip(installCmds['espeak'] as String),
                        ],
                      ),
                    ),
                  Row(
                    children: [
                      Expanded(
                        child: DropdownButtonFormField<String>(
                          initialValue: _selectedDrive,
                          dropdownColor: const Color(0xFF141417),
                          style: const TextStyle(color: Colors.white, fontSize: 13),
                          decoration: InputDecoration(
                            labelText: 'Drive',
                            labelStyle: const TextStyle(color: Colors.white60, fontSize: 12),
                            filled: true,
                            fillColor: const Color(0xFF141417),
                            contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                            border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
                          ),
                          items: _drives.map((d) {
                            return DropdownMenuItem<String>(
                              value: d['drive'] as String,
                              child: Text('${d['drive']} (${d['path']})'),
                            );
                          }).toList(),
                          onChanged: (v) => setState(() => _selectedDrive = v),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.icon(
                        onPressed: _uploading ? null : _uploadBook,
                        icon: _uploading
                            ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.upload_file, size: 18),
                        label: const Text('Upload'),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton.icon(
                        onPressed: _drives.isEmpty ? null : _showHddBookPicker,
                        style: OutlinedButton.styleFrom(
                          foregroundColor: Colors.white,
                          side: const BorderSide(color: Colors.white24),
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                        ),
                        icon: const Icon(Icons.storage, size: 18),
                        label: const Text('HDD'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  if (_uploading)
                    Container(
                      margin: const EdgeInsets.only(bottom: 10),
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: const Color(0xFF141417),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: const Color(0xFF38BDF8).withValues(alpha: 0.45)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFF38BDF8)),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  'Uploading ${_uploadLabel.isNotEmpty ? _uploadLabel : "book"}...',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600),
                                ),
                              ),
                              Text(
                                '${(_uploadProgress * 100).toStringAsFixed(0)}%',
                                style: const TextStyle(color: Color(0xFF38BDF8), fontSize: 13, fontWeight: FontWeight.w700),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(6),
                            child: LinearProgressIndicator(
                              value: _uploadProgress > 0 ? _uploadProgress : null,
                              minHeight: 6,
                              backgroundColor: Colors.white12,
                              valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFF38BDF8)),
                            ),
                          ),
                        ],
                      ),
                    ),
                  TextField(
                    style: const TextStyle(color: Colors.white),
                    decoration: InputDecoration(
                      hintText: 'Search books or authors...',
                      hintStyle: const TextStyle(color: Colors.white54),
                      prefixIcon: const Icon(Icons.search, color: Colors.white54, size: 20),
                      filled: true,
                      fillColor: const Color(0xFF141417),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
                    ),
                    onChanged: (v) {
                      _query = v;
                      _loadBooks();
                    },
                  ),
                  if (_continueListening.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    const Text('Continue Listening', style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w700)),
                    const SizedBox(height: 8),
                    SizedBox(
                      height: 170,
                      child: ListView.builder(
                        scrollDirection: Axis.horizontal,
                        itemCount: _continueListening.length,
                        itemBuilder: (_, idx) {
                          final b = _continueListening[idx] as Map<String, dynamic>;
                          final bid = b['id'] as int;
                          final dur = ((b['duration_seconds'] as num?) ?? 0).toDouble();
                          final pos = ((b['resume_position_seconds'] as num?) ?? 0).toDouble();
                          final prog = dur > 0 ? (pos / dur).clamp(0.0, 1.0) : 0.0;
                          return GestureDetector(
                            onTap: () => _openBook(bid),
                            child: Container(
                              width: 106,
                              margin: const EdgeInsets.only(right: 10),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(10),
                                    child: CachedNetworkImage(
                                      imageUrl: widget.api.bookCoverUrl(bid),
                                      width: 106,
                                      height: 132,
                                      fit: BoxFit.cover,
                                      errorWidget: (_, _, _) => Container(width: 106, height: 132, color: const Color(0xFF18181B)),
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  LinearProgressIndicator(value: prog, minHeight: 3, backgroundColor: Colors.white12),
                                  const SizedBox(height: 4),
                                  Text(
                                    b['title'] as String? ?? '',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w600),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  if (_items.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 48),
                      child: Center(
                        child: Text('No books yet. Upload .epub, .pdf, or .txt', style: TextStyle(color: Colors.white54)),
                      ),
                    )
                  else
                    GridView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      itemCount: _items.length,
                      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: MediaQuery.sizeOf(context).width >= 1050
                            ? 6
                            : (MediaQuery.sizeOf(context).width >= 720 ? 4 : 3),
                        mainAxisSpacing: 10,
                        crossAxisSpacing: 10,
                        childAspectRatio: 0.56,
                      ),
                      itemBuilder: (_, idx) {
                        final b = _items[idx] as Map<String, dynamic>;
                        final bid = b['id'] as int;
                        final status = (b['audiobook_status'] as String?) ?? 'none';
                        return GestureDetector(
                          onTap: () => _openBook(bid),
                          child: Container(
                            decoration: BoxDecoration(
                              color: const Color(0xFF141417),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: Colors.white10),
                            ),
                            clipBehavior: Clip.antiAlias,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  child: CachedNetworkImage(
                                    imageUrl: widget.api.bookCoverUrl(bid),
                                    width: double.infinity,
                                    fit: BoxFit.cover,
                                    errorWidget: (_, _, _) => Container(color: const Color(0xFF18181B)),
                                  ),
                                ),
                                Padding(
                                  padding: const EdgeInsets.all(6),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        b['title'] as String? ?? '',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w600),
                                      ),
                                      Text(
                                        (b['author'] as String?) ?? 'Unknown',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(color: Colors.white54, fontSize: 10),
                                      ),
                                      const SizedBox(height: 3),
                                      Text(
                                        '${(b['format'] ?? '').toString().toUpperCase()} • $status',
                                        style: TextStyle(color: _statusColor(status), fontSize: 9, fontWeight: FontWeight.w700),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                ],
              ),
            ),
            ),
          ),
    );
  }

  Widget _cmdChip(String cmd) {
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Row(
        children: [
          Expanded(
            child: Text(cmd, style: const TextStyle(color: Colors.white, fontSize: 11, fontFamily: 'monospace')),
          ),
          IconButton(
            icon: const Icon(Icons.copy, size: 15, color: Colors.amber),
            onPressed: () {
              Clipboard.setData(ClipboardData(text: cmd));
              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Copied command')));
            },
          ),
        ],
      ),
    );
  }

  Future<void> _openBook(int bookId) async {
    final voices = (_status?['voices'] as List<dynamic>?) ?? [];
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => BookDetailScreen(
          api: widget.api,
          audio: widget.audio,
          bookId: bookId,
          voices: voices,
        ),
      ),
    );
    _loadBooks();
  }
}

class BookDetailScreen extends StatefulWidget {
  final CloudApiClient api;
  final AudioController audio;
  final int bookId;
  final List<dynamic> voices;

  const BookDetailScreen({
    super.key,
    required this.api,
    required this.audio,
    required this.bookId,
    required this.voices,
  });

  @override
  State<BookDetailScreen> createState() => _BookDetailScreenState();
}

class _BookDetailScreenState extends State<BookDetailScreen> {
  Map<String, dynamic>? _book;
  String _voice = 'af_heart';
  double _speed = 1.0;
  int _activeChapterIdx = 0;
  bool _showLogs = false;
  Timer? _pollTimer;
  Timer? _progressTimer;
  Timer? _sleepTimer;
  String _sleepLabel = 'Off';
  bool _stopAtChapterEnd = false;

  @override
  void initState() {
    super.initState();
    _loadDetail();
    widget.audio.addListener(_onAudioUpdate);
    _progressTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (widget.audio.isPlaying) _saveProgress();
    });
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _progressTimer?.cancel();
    _sleepTimer?.cancel();
    widget.audio.removeListener(_onAudioUpdate);
    _saveProgress();
    super.dispose();
  }

  void _onAudioUpdate() {
    if (!mounted) return;
    if (_stopAtChapterEnd && widget.audio.duration > Duration.zero) {
      final remain = widget.audio.duration - widget.audio.position;
      if (remain.inSeconds <= 1 && widget.audio.isPlaying) {
        _stopAtChapterEnd = false;
        _sleepLabel = 'Off';
        widget.audio.togglePlay();
      }
    }
    setState(() {});
  }

  Future<void> _loadDetail() async {
    try {
      final b = await widget.api.getBookDetail(widget.bookId);
      if (!mounted) return;
      setState(() {
        _book = b;
        _voice = (b['voice'] as String?) ?? _voice;
        _speed = ((b['speed'] as num?) ?? _speed).toDouble().clamp(0.8, 1.5);
        _activeChapterIdx = (b['resume_chapter_index'] as int?) ?? 0;
      });
      final st = b['audiobook_status'] as String? ?? 'none';
      if (st == 'queued' || st == 'converting') {
        _startPolling();
      } else {
        _pollTimer?.cancel();
        _pollTimer = null;
      }
    } catch (_) {}
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) async {
      await _loadDetail();
    });
  }

  Future<void> _saveProgress() async {
    final b = _book;
    if (b == null) return;
    final posSec = widget.audio.position.inMilliseconds / 1000.0;
    if (posSec > 0) {
      await widget.api.saveBookProgress(widget.bookId, posSec, _activeChapterIdx, widget.audio.speed);
    }
  }

  Future<void> _playChapter(int chIdx, {Duration? startPosition}) async {
    final b = _book;
    if (b == null) return;
    final chapters = (b['chapters'] as List<dynamic>?) ?? [];
    final ch = chapters.cast<Map<String, dynamic>?>().firstWhere(
          (c) => c?['chapter_index'] == chIdx,
          orElse: () => null,
        );
    setState(() => _activeChapterIdx = chIdx);
    await widget.audio.playExternalUrl(
      id: 'book:${widget.bookId}:ch:$chIdx',
      url: widget.api.bookStreamUrl(widget.bookId, chapterIndex: chIdx),
      title: '${b['title']} • ${ch?['title'] ?? 'Chapter ${chIdx + 1}'}',
      artist: (b['author'] as String?) ?? 'Audiobook',
      album: (b['title'] as String?) ?? 'Audiobook',
      startPosition: startPosition,
      durationSeconds: ((ch?['duration_seconds'] as num?) ?? 0).round(),
      playbackSpeed: _speed,
    );
  }

  void _pickSleepTimer() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF141417),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(title: Text('Sleep Timer', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700))),
            for (final opt in [
              ('Off', 0, false),
              ('15 minutes', 15, false),
              ('30 minutes', 30, false),
              ('60 minutes', 60, false),
              ('End of chapter', 0, true),
            ])
              ListTile(
                title: Text(opt.$1, style: const TextStyle(color: Colors.white)),
                onTap: () {
                  Navigator.pop(ctx);
                  _sleepTimer?.cancel();
                  _stopAtChapterEnd = opt.$3;
                  setState(() => _sleepLabel = opt.$1);
                  if (opt.$2 > 0) {
                    _sleepTimer = Timer(Duration(minutes: opt.$2), () {
                      if (widget.audio.isPlaying) widget.audio.togglePlay();
                      if (mounted) setState(() => _sleepLabel = 'Off');
                    });
                  }
                },
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final b = _book;
    if (b == null) {
      return const Scaffold(
        backgroundColor: Color(0xFF09090B),
        body: Center(child: CircularProgressIndicator()),
      );
    }
    final status = (b['audiobook_status'] as String?) ?? 'none';
    final chapters = (b['chapters'] as List<dynamic>?) ?? [];
    final jobs = (b['jobs'] as List<dynamic>?) ?? [];
    final latestJob = jobs.isNotEmpty ? Map<String, dynamic>.from(jobs.first as Map) : null;
    final jobActive = status == 'queued' || status == 'converting';
    final maxSec = widget.audio.duration.inSeconds > 0 ? widget.audio.duration.inSeconds.toDouble() : 1.0;
    final curSec = widget.audio.position.inSeconds.toDouble().clamp(0.0, maxSec);

    return Scaffold(
      backgroundColor: const Color(0xFF09090B),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        foregroundColor: Colors.white,
        title: Text(b['title'] as String? ?? 'Book', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 16)),
        actions: [
          IconButton(
            icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
            onPressed: () async {
              await widget.api.deleteBook(widget.bookId);
              if (context.mounted) Navigator.pop(context);
            },
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 30),
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: CachedNetworkImage(
                  imageUrl: widget.api.bookCoverUrl(widget.bookId),
                  width: 100,
                  height: 145,
                  fit: BoxFit.cover,
                  errorWidget: (_, _, _) => Container(width: 100, height: 145, color: const Color(0xFF18181B)),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(b['title'] as String? ?? '', style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w700)),
                    const SizedBox(height: 4),
                    Text((b['author'] as String?) ?? 'Unknown', style: const TextStyle(color: Colors.white70, fontSize: 13)),
                    const SizedBox(height: 8),
                    Text('${(b['format'] ?? '').toString().toUpperCase()} • ${chapters.length} chapter(s) • $status', style: const TextStyle(color: Color(0xFF38BDF8), fontSize: 11, fontWeight: FontWeight.w600)),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          // Converter panel
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(color: const Color(0xFF141417), borderRadius: BorderRadius.circular(16)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Generate Audiobook (Kokoro-82M)', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700, fontSize: 13)),
                const SizedBox(height: 10),
                if (widget.voices.isNotEmpty)
                  DropdownButtonFormField<String>(
                    initialValue: widget.voices.any((v) => v['id'] == _voice) ? _voice : widget.voices.first['id'] as String,
                    dropdownColor: const Color(0xFF18181B),
                    style: const TextStyle(color: Colors.white, fontSize: 13),
                    decoration: InputDecoration(
                      labelText: 'Voice',
                      labelStyle: const TextStyle(color: Colors.white60, fontSize: 12),
                      filled: true,
                      fillColor: const Color(0xFF09090B),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
                    ),
                    items: widget.voices.map((v) {
                      return DropdownMenuItem<String>(value: v['id'] as String, child: Text(v['label'] as String));
                    }).toList(),
                    onChanged: (v) => setState(() => _voice = v ?? _voice),
                  ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Text('Speed ${_speed.toStringAsFixed(2)}x', style: const TextStyle(color: Colors.white70, fontSize: 12)),
                    Expanded(
                      child: Slider(
                        value: _speed,
                        min: 0.8,
                        max: 1.5,
                        divisions: 14,
                        onChanged: (v) => setState(() => _speed = v),
                      ),
                    ),
                  ],
                ),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: jobActive
                            ? null
                            : () async {
                                await widget.api.convertBook(widget.bookId, _voice, _speed);
                                await _loadDetail();
                                _startPolling();
                              },
                        icon: const Icon(Icons.record_voice_over, size: 18),
                        label: Text(status == 'ready' ? 'Re-convert' : 'Generate Audiobook'),
                      ),
                    ),
                    if (jobActive && latestJob != null) ...[
                      const SizedBox(width: 8),
                      TextButton(
                        onPressed: () async {
                          await widget.api.cancelBookJob(latestJob['job_id'] as String);
                          await _loadDetail();
                        },
                        child: const Text('Cancel', style: TextStyle(color: Colors.redAccent)),
                      ),
                    ],
                  ],
                ),
                if (latestJob != null) ...[
                  const SizedBox(height: 10),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Text(
                          '${latestJob['current_chapter'] ?? ''}${latestJob['eta'] != null && (latestJob['eta'] as String).isNotEmpty ? ' • ETA ${latestJob['eta']}' : ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: Colors.white70, fontSize: 11),
                        ),
                      ),
                      Text('${((latestJob['progress_percent'] as num?) ?? 0).round()}%', style: const TextStyle(color: Color(0xFF38BDF8), fontSize: 11, fontWeight: FontWeight.w700)),
                    ],
                  ),
                  const SizedBox(height: 4),
                  LinearProgressIndicator(value: (((latestJob['progress_percent'] as num?) ?? 0) / 100.0).clamp(0.0, 1.0)),
                  TextButton(
                    onPressed: () => setState(() => _showLogs = !_showLogs),
                    child: Text(_showLogs ? 'Hide Log' : 'Show Log', style: const TextStyle(fontSize: 11)),
                  ),
                  if (_showLogs)
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(color: Colors.black, borderRadius: BorderRadius.circular(8)),
                      child: Text(
                        ((latestJob['log_tail'] as List<dynamic>?) ?? []).join('\n'),
                        style: const TextStyle(color: Colors.white70, fontSize: 10, fontFamily: 'monospace'),
                      ),
                    ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 14),
          // Audiobook Player controls
          if (status == 'ready' || chapters.any((c) => c['status'] == 'ready'))
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(color: const Color(0xFF141417), borderRadius: BorderRadius.circular(16)),
              child: Column(
                children: [
                  Slider(
                    value: curSec,
                    max: maxSec,
                    onChanged: (v) => widget.audio.seek(Duration(seconds: v.round())),
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceAround,
                    children: [
                      TextButton(
                        onPressed: () => widget.audio.seekBy(-15),
                        child: const Text('-15s', style: TextStyle(color: Colors.white)),
                      ),
                      IconButton(
                        icon: Icon(widget.audio.isPlaying ? Icons.pause_circle_filled : Icons.play_circle_filled, size: 52, color: Colors.white),
                        onPressed: () {
                          if (widget.audio.currentTrack?['album'] != b['title']) {
                            _playChapter(
                              _activeChapterIdx,
                              startPosition: Duration(seconds: ((b['resume_position_seconds'] as num?) ?? 0).round()),
                            );
                          } else {
                            widget.audio.togglePlay();
                          }
                        },
                      ),
                      TextButton(
                        onPressed: () => widget.audio.seekBy(30),
                        child: const Text('+30s', style: TextStyle(color: Colors.white)),
                      ),
                    ],
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      PopupMenuButton<double>(
                        onSelected: (s) => widget.audio.setPlaybackSpeed(s),
                        itemBuilder: (_) => const [0.8, 1.0, 1.25, 1.5, 1.75, 2.0]
                            .map((s) => PopupMenuItem(value: s, child: Text('${s}x')))
                            .toList(),
                        child: Chip(label: Text('${widget.audio.speed}x')),
                      ),
                      ActionChip(
                        avatar: const Icon(Icons.bedtime_outlined, size: 16),
                        label: Text('Sleep: $_sleepLabel'),
                        onPressed: _pickSleepTimer,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          const SizedBox(height: 16),
          const Text('CHAPTERS', style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          ...chapters.map((c) {
            final cm = c as Map<String, dynamic>;
            final idx = cm['chapter_index'] as int;
            final ready = cm['status'] == 'ready';
            return ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 10),
              selected: idx == _activeChapterIdx,
              selectedTileColor: const Color(0xFF38BDF8).withValues(alpha: 0.14),
              leading: Icon(ready ? Icons.play_arrow_rounded : Icons.hourglass_empty, color: ready ? const Color(0xFF4ADE80) : Colors.white38),
              title: Text(cm['title'] as String? ?? 'Chapter ${idx + 1}', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white, fontSize: 13)),
              trailing: Text(cm['status'] as String? ?? 'pending', style: TextStyle(color: ready ? const Color(0xFF4ADE80) : Colors.white54, fontSize: 11)),
              onTap: ready ? () => _playChapter(idx) : null,
            );
          }),
        ],
      ),
    );
  }
}
