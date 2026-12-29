import 'dart:async';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import '../services/api_client.dart';
import '../widgets/auth_network_image.dart';
import '../widgets/dialogs.dart';
import '../widgets/reader_sheets.dart';

class BooksScreen extends StatefulWidget {
  final CloudApiClient api;
  final String? activeDrive;

  const BooksScreen({
    super.key,
    required this.api,
    this.activeDrive,
  });

  @override
  State<BooksScreen> createState() => _BooksScreenState();
}

class _BooksScreenState extends State<BooksScreen> {
  List<dynamic> _items = [];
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
          .where((d) => d['available'] == true)
          .toList();
      setState(() {
        _drives = drives;
        if (_selectedDrive == null || !drives.any((d) => d['drive'] == _selectedDrive)) {
          _selectedDrive = drives.isNotEmpty ? drives.first['drive'] as String? : null;
        }
      });
    } catch (_) {}
  }

  Future<void> _loadBooks() async {
    try {
      final data = await widget.api.getBooks(q: _query, includeOffline: true);
      if (!mounted) return;
      setState(() {
        _items = (data['items'] as List<dynamic>?) ?? [];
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
      allowedExtensions: ['pdf', 'epub', 'txt', 'md'],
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
          SnackBar(content: Text('Saved ${files.length} book(s)')),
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

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF09090B),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        foregroundColor: Colors.white,
        title: Text('Books • ${_items.length}', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        actions: [
          IconButton(
            tooltip: 'Reading Stats',
            icon: const Icon(Icons.auto_graph, size: 20),
            onPressed: () => showBooksAnalyticsSheet(context, widget.api),
          ),
          IconButton(
            tooltip: 'Rescan',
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
                          if (!widget.api.isReadOnly) ...[
                            const SizedBox(width: 8),
                            FilledButton.icon(
                              onPressed: _uploading || _selectedDrive == null ? null : _uploadBook,
                              icon: _uploading
                                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                                  : const Icon(Icons.upload_file, size: 18),
                              label: const Text('Upload'),
                            ),
                          ],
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
                      const SizedBox(height: 16),
                      if (_items.isEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 48),
                          child: Center(
                            child: Text('No books available in storage. Upload .pdf, .epub, or .txt', style: TextStyle(color: Colors.white54)),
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
                            childAspectRatio: 0.58,
                          ),
                          itemBuilder: (_, idx) {
                            final b = _items[idx] as Map<String, dynamic>;
                            final bid = b['id'] as int;
                            final pages = (b['chapter_count'] as int?) ?? 0;
                            final fmt = (b['format'] ?? '').toString().toUpperCase();
                            final available = b['available'] != false;
                            final reason = b['unavailable_reason'] as String?;
                            final progressPct = ((b['progress_pct'] as num?)?.toDouble() ?? 0.0).clamp(0.0, 100.0);

                            return GestureDetector(
                              onTap: () => _handleBookTap(b),
                              child: Container(
                                decoration: BoxDecoration(
                                  color: const Color(0xFF141417),
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(
                                    color: available ? Colors.white10 : Colors.amber.withValues(alpha: 0.4),
                                  ),
                                ),
                                clipBehavior: Clip.antiAlias,
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Expanded(
                                      child: Stack(
                                        fit: StackFit.expand,
                                        children: [
                                          Opacity(
                                            opacity: available ? 1.0 : 0.45,
                                            child: AuthNetworkImage(
                                              url: widget.api.bookCoverUrl(bid),
                                              api: widget.api,
                                              width: double.infinity,
                                              fit: BoxFit.cover,
                                              errorWidget: (_, _, _) => Container(
                                                color: const Color(0xFF18181B),
                                                child: const Center(
                                                  child: Icon(Icons.picture_as_pdf_outlined, color: Colors.white38, size: 32),
                                                ),
                                              ),
                                            ),
                                          ),
                                          if (!available)
                                            Positioned(
                                              top: 6,
                                              left: 6,
                                              child: Container(
                                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                                                decoration: BoxDecoration(
                                                  color: reason == 'file_missing'
                                                      ? Colors.redAccent.withValues(alpha: 0.9)
                                                      : Colors.amber.withValues(alpha: 0.9),
                                                  borderRadius: BorderRadius.circular(6),
                                                ),
                                                child: Text(
                                                  reason == 'file_missing' ? 'Missing File' : 'Offline',
                                                  style: const TextStyle(color: Colors.black, fontSize: 9, fontWeight: FontWeight.w800),
                                                ),
                                              ),
                                            ),
                                          if (progressPct > 0)
                                            Positioned(
                                              left: 0,
                                              right: 0,
                                              bottom: 0,
                                              child: LinearProgressIndicator(
                                                value: progressPct / 100.0,
                                                minHeight: 3,
                                                backgroundColor: Colors.black54,
                                                valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFF38BDF8)),
                                              ),
                                            ),
                                        ],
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
                                            pages > 0 ? '$fmt • $pages ${fmt == "PDF" ? "pages" : "ch"}' : fmt,
                                            style: const TextStyle(color: Color(0xFF38BDF8), fontSize: 9, fontWeight: FontWeight.w700),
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

  Future<void> _handleBookTap(Map<String, dynamic> b) async {
    final bid = b['id'] as int;
    final available = b['available'] != false;
    final reason = b['unavailable_reason'] as String?;

    if (!available && reason == 'file_missing') {
      if (widget.api.isReadOnly) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Book file is missing from storage.')),
        );
        return;
      }
      final relinked = await showRelinkBookDialog(context, api: widget.api, book: b);
      if (relinked) await _loadBooks();
      return;
    }
    if (!available && reason == 'drive_offline') {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Drive ${b['drive'] ?? ''} is currently offline.')),
      );
      return;
    }
    await _openBook(bid);
  }

  Future<void> _openBook(int bookId) async {
    final deleted = await Navigator.of(context).push<Map<String, dynamic>>(
      MaterialPageRoute(
        builder: (_) => BookDetailScreen(
          api: widget.api,
          bookId: bookId,
        ),
      ),
    );
    await _loadBooks();
    if (deleted != null && mounted) {
      showUndoTrashSnackBar(
        context,
        api: widget.api,
        trashId: deleted['trash_id'] as int?,
        label: (deleted['title'] as String?) ?? 'Book',
        onRestored: _loadBooks,
      );
    }
  }
}

class BookDetailScreen extends StatefulWidget {
  final CloudApiClient api;
  final int bookId;

  const BookDetailScreen({
    super.key,
    required this.api,
    required this.bookId,
  });

  @override
  State<BookDetailScreen> createState() => _BookDetailScreenState();
}

class _BookDetailScreenState extends State<BookDetailScreen> with WidgetsBindingObserver {
  ReaderPreferences _prefs = const ReaderPreferences();
  Map<String, dynamic>? _book;
  Map<String, dynamic>? _content;
  List<Map<String, dynamic>> _chapters = [];
  final Map<int, Map<String, dynamic>> _chapterCache = {};
  List<Map<String, dynamic>> _tocItems = [];
  List<Map<String, dynamic>> _bookmarks = [];
  List<Map<String, dynamic>> _annotations = [];

  bool _loading = true;
  bool _loadingChapter = false;
  String? _error;
  String? _unavailableReason;

  // PDF state
  int _currentPage = 0;
  PageController? _pageCtrl;
  final ScrollController _pdfContinuousCtrl = ScrollController();
  bool _showThumbStrip = false;

  // Text/EPUB chapter state
  int _currentChapter = 0;
  final ScrollController _textScrollCtrl = ScrollController();

  // Cross-device resume banner
  String? _resumeBannerText;
  int? _resumeTargetPageOrChapter;

  // Active reading timer
  Timer? _readingTimer;
  int _pendingSeconds = 0;
  int _initialPageOrChapter = 0;
  bool _isForeground = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initReader();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = state == AppLifecycleState.resumed;
    if (!active && _isForeground) {
      _isForeground = false;
      _flushReadingSession();
    } else if (active && !_isForeground) {
      _isForeground = true;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _readingTimer?.cancel();
    _flushReadingSession();
    _saveCurrentProgress();
    _pageCtrl?.dispose();
    _pdfContinuousCtrl.dispose();
    _textScrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _initReader() async {
    _prefs = await ReaderPreferences.load();
    await _loadBook();
    _readingTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (!_isForeground || _loading || _error != null) return;
      _pendingSeconds += 15;
      if (_pendingSeconds >= 30) {
        _flushReadingSession();
      }
    });
  }

  Future<void> _flushReadingSession() async {
    if (_pendingSeconds <= 0 || _book == null) return;
    final secs = _pendingSeconds;
    _pendingSeconds = 0;
    final isPdf = (_book?['format'] ?? '').toString().toLowerCase() == 'pdf';
    final currentPos = isPdf ? _currentPage : _currentChapter;
    final delta = (currentPos - _initialPageOrChapter).abs();
    _initialPageOrChapter = currentPos;
    try {
      await widget.api.recordBookReadingSession(
        widget.bookId,
        durationSec: secs,
        pagesDelta: delta,
      );
    } catch (_) {}
  }

  Future<void> _saveCurrentProgress() async {
    if (_book == null) return;
    final isPdf = (_book?['format'] ?? '').toString().toLowerCase() == 'pdf';
    if (isPdf) {
      final pageCount = (_content?['page_count'] as int?) ?? (_book?['chapter_count'] as int?) ?? 0;
      final pct = pageCount > 0 ? ((_currentPage + 1) / pageCount * 100.0).clamp(0.0, 100.0) : 0.0;
      await widget.api.saveBookProgress(
        widget.bookId,
        _currentPage,
        currentPage: _currentPage + 1,
        progressPct: pct,
        completed: pageCount > 0 && (_currentPage + 1) >= pageCount,
      );
    } else {
      final totalCh = _chapters.isNotEmpty ? _chapters.length : 1;
      final pct = ((_currentChapter + 1) / totalCh * 100.0).clamp(0.0, 100.0);
      await widget.api.saveBookProgress(
        widget.bookId,
        _currentChapter,
        currentChapter: _currentChapter,
        progressPct: pct,
        completed: totalCh > 0 && (_currentChapter + 1) >= totalCh,
      );
    }
  }

  Future<void> _loadStudyData() async {
    try {
      final results = await Future.wait([
        widget.api.getBookBookmarks(widget.bookId),
        widget.api.getBookAnnotations(widget.bookId),
      ]);
      if (!mounted) return;
      setState(() {
        _bookmarks = ((results[0]['bookmarks'] as List?) ?? [])
            .map((e) => Map<String, dynamic>.from(e as Map))
            .toList();
        _annotations = ((results[1]['annotations'] as List?) ?? [])
            .map((e) => Map<String, dynamic>.from(e as Map))
            .toList();
      });
    } catch (_) {}
  }

  Future<void> _loadBook() async {
    try {
      final detail = await widget.api.getBookDetail(widget.bookId);
      if (!mounted) return;
      if (detail['available'] == false) {
        setState(() {
          _book = detail;
          _unavailableReason = detail['unavailable_reason'] as String? ?? 'file_missing';
          _error = _unavailableReason == 'drive_offline'
              ? 'Drive ${detail['drive'] ?? ''} is currently offline.'
              : 'Book file is missing from storage.';
          _loading = false;
        });
        return;
      }

      final fmt = (detail['format'] ?? '').toString().toLowerCase();
      Map<String, dynamic>? stateResp;
      try {
        stateResp = await widget.api.getBookState(widget.bookId);
      } catch (_) {}
      await _loadStudyData();

      if (fmt == 'pdf') {
        final content = await widget.api.getBookContent(widget.bookId);
        List<Map<String, dynamic>> toc = [];
        try {
          final tocResp = await widget.api.getBookToc(widget.bookId);
          toc = ((tocResp['toc'] as List?) ?? [])
              .map((e) => Map<String, dynamic>.from(e as Map))
              .toList();
        } catch (_) {}

        if (!mounted) return;
        final savedState = stateResp?['state'] as Map<String, dynamic>?;
        final statePage = (savedState?['current_page'] as int?);
        final resumePage = statePage != null && statePage > 0
            ? statePage - 1
            : ((content['resume_page'] as int?) ?? 0);
        final pageCount = (content['page_count'] as int?) ?? 0;
        final safePage = pageCount > 0 ? resumePage.clamp(0, pageCount - 1) : 0;

        _pageCtrl?.dispose();
        _pageCtrl = PageController(initialPage: safePage);
        _initialPageOrChapter = safePage;

        final lastDevice = savedState?['last_device_name'] as String?;
        setState(() {
          _book = detail;
          _content = content;
          _tocItems = toc;
          _currentPage = safePage;
          if (lastDevice != null && lastDevice.isNotEmpty && safePage > 0) {
            _resumeBannerText = 'Resume from $lastDevice • Page ${safePage + 1}';
            _resumeTargetPageOrChapter = safePage;
          }
          _loading = false;
        });
        _prefetchPdfPages(safePage, pageCount);
      } else {
        // EPUB / TXT / MD incremental chapters
        List<Map<String, dynamic>> chapters = [];
        try {
          final chResp = await widget.api.getBookChapters(widget.bookId);
          chapters = ((chResp['chapters'] as List?) ?? [])
              .map((e) => Map<String, dynamic>.from(e as Map))
              .toList();
        } catch (_) {}

        final savedState = stateResp?['state'] as Map<String, dynamic>?;
        final savedCh = (savedState?['current_chapter'] as int?) ?? (detail['resume_chapter_index'] as int?) ?? 0;
        final safeCh = chapters.isNotEmpty ? savedCh.clamp(0, chapters.length - 1) : 0;
        _initialPageOrChapter = safeCh;

        Map<String, dynamic>? fallbackContent;
        if (chapters.isNotEmpty) {
          final chData = await widget.api.getBookChapter(widget.bookId, safeCh);
          _chapterCache[safeCh] = chData;
          _prefetchChapter(safeCh + 1, chapters.length);
        } else {
          fallbackContent = await widget.api.getBookContent(widget.bookId);
        }

        if (!mounted) return;
        final lastDevice = savedState?['last_device_name'] as String?;
        setState(() {
          _book = detail;
          _chapters = chapters;
          _tocItems = chapters;
          _content = fallbackContent;
          _currentChapter = safeCh;
          if (lastDevice != null && lastDevice.isNotEmpty && safeCh > 0) {
            _resumeBannerText = 'Resume from $lastDevice • Chapter ${safeCh + 1}';
            _resumeTargetPageOrChapter = safeCh;
          }
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  void _prefetchPdfPages(int current, int total) {
    for (final offset in [1, 2]) {
      final target = current + offset;
      if (target >= 0 && target < total && mounted) {
        final url = widget.api.bookPageUrl(widget.bookId, target, scale: 1.6);
        if (kIsWeb) {
          unawaited(widget.api.getAuthenticatedBytes(url));
        } else {
          precacheImage(
            CachedNetworkImageProvider(
              url,
              cacheKey: AuthNetworkImage.cacheKeyForUrl(
                url,
                serverId: widget.api.savedServerId,
              ),
              cacheManager: widget.api.pinnedCacheManager,
            ),
            context,
          );
        }
      }
    }
  }

  void _prefetchChapter(int idx, int total) {
    if (idx < 0 || idx >= total || _chapterCache.containsKey(idx)) return;
    unawaited(
      widget.api.getBookChapter(widget.bookId, idx).then((data) {
        _chapterCache[idx] = data;
      }).catchError((_) {}),
    );
  }

  Future<void> _goToChapter(int idx) async {
    if (_chapters.isEmpty) return;
    final safe = idx.clamp(0, _chapters.length - 1);
    if (!_chapterCache.containsKey(safe)) {
      setState(() => _loadingChapter = true);
      try {
        final data = await widget.api.getBookChapter(widget.bookId, safe);
        _chapterCache[safe] = data;
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Failed to load chapter: $e')));
        }
      } finally {
        if (mounted) setState(() => _loadingChapter = false);
      }
    }
    if (!mounted) return;
    setState(() => _currentChapter = safe);
    if (_textScrollCtrl.hasClients) _textScrollCtrl.jumpTo(0);
    _prefetchChapter(safe + 1, _chapters.length);
    unawaited(_saveCurrentProgress());
  }

  void _goToPdfPage(int idx, int pageCount) {
    final safe = idx.clamp(0, pageCount - 1);
    setState(() => _currentPage = safe);
    if (!_prefs.pdfContinuous && _pageCtrl != null && _pageCtrl!.hasClients) {
      _pageCtrl!.jumpToPage(safe);
    } else if (_prefs.pdfContinuous && _pdfContinuousCtrl.hasClients) {
      final itemHeight = MediaQuery.sizeOf(context).height * 0.72;
      _pdfContinuousCtrl.jumpTo((safe * itemHeight).clamp(0.0, _pdfContinuousCtrl.position.maxScrollExtent));
    }
    _prefetchPdfPages(safe, pageCount);
    unawaited(_saveCurrentProgress());
  }

  bool get _isCurrentLocationBookmarked {
    final isPdf = (_book?['format'] ?? '').toString().toLowerCase() == 'pdf';
    if (isPdf) {
      return _bookmarks.any((b) => (b['page_number'] as int?) == (_currentPage + 1));
    }
    return _bookmarks.any((b) => (b['chapter_index'] as int?) == _currentChapter);
  }

  Future<void> _toggleBookmark() async {
    if (widget.api.isReadOnly) return;
    final isPdf = (_book?['format'] ?? '').toString().toLowerCase() == 'pdf';
    try {
      if (_isCurrentLocationBookmarked) {
        final match = _bookmarks.firstWhere(
          (b) => isPdf
              ? (b['page_number'] as int?) == (_currentPage + 1)
              : (b['chapter_index'] as int?) == _currentChapter,
        );
        await widget.api.deleteBookBookmark(widget.bookId, match['id'] as int);
      } else {
        await widget.api.createBookBookmark(
          widget.bookId,
          pageNumber: isPdf ? (_currentPage + 1) : 1,
          chapterIndex: isPdf ? 0 : _currentChapter,
          label: isPdf ? 'Page ${_currentPage + 1}' : 'Chapter ${_currentChapter + 1}',
        );
      }
      await _loadStudyData();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Bookmark error: $e')));
      }
    }
  }

  Future<void> _promptCreateAnnotation({String prefilledText = ''}) async {
    if (widget.api.isReadOnly) return;
    final isPdf = (_book?['format'] ?? '').toString().toLowerCase() == 'pdf';
    final noteCtrl = TextEditingController();
    var pickedColor = 'amber';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDState) => AlertDialog(
          backgroundColor: const Color(0xFF141417),
          title: const Text('Add Highlight / Note', style: TextStyle(color: Colors.white, fontSize: 16)),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (prefilledText.isNotEmpty)
                Container(
                  margin: const EdgeInsets.only(bottom: 10),
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: Colors.white10,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    '"$prefilledText"',
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white70, fontSize: 12, fontStyle: FontStyle.italic),
                  ),
                ),
              TextField(
                controller: noteCtrl,
                maxLines: 3,
                autofocus: true,
                style: const TextStyle(color: Colors.white),
                decoration: const InputDecoration(
                  hintText: 'Write your note...',
                  hintStyle: TextStyle(color: Colors.white54),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  ('amber', const Color(0xFFF59E0B)),
                  ('green', const Color(0xFF22C55E)),
                  ('blue', const Color(0xFF38BDF8)),
                  ('pink', const Color(0xFFF472B6)),
                ].map((pair) {
                  return GestureDetector(
                    onTap: () => setDState(() => pickedColor = pair.$1),
                    child: CircleAvatar(
                      radius: 14,
                      backgroundColor: pair.$2,
                      child: pickedColor == pair.$1
                          ? const Icon(Icons.check, size: 16, color: Colors.black)
                          : null,
                    ),
                  );
                }).toList(),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save')),
          ],
        ),
      ),
    );
    if (ok == true) {
      try {
        await widget.api.createBookAnnotation(
          widget.bookId,
          pageNumber: isPdf ? (_currentPage + 1) : 1,
          chapterIndex: isPdf ? 0 : _currentChapter,
          selectedText: prefilledText,
          note: noteCtrl.text.trim(),
          color: pickedColor,
        );
        await _loadStudyData();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Saved note')));
        }
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Save note failed: $e')));
        }
      }
    }
  }

  Future<void> _jumpToPageDialog(int pageCount) async {
    final ctrl = TextEditingController(text: '${_currentPage + 1}');
    final picked = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF141417),
        title: const Text('Go to Page', style: TextStyle(color: Colors.white, fontSize: 16)),
        content: TextField(
          controller: ctrl,
          keyboardType: TextInputType.number,
          autofocus: true,
          style: const TextStyle(color: Colors.white),
          decoration: InputDecoration(
            hintText: '1 - $pageCount',
            hintStyle: const TextStyle(color: Colors.white54),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
            onPressed: () {
              final p = int.tryParse(ctrl.text.trim());
              if (p != null && p >= 1 && p <= pageCount) {
                Navigator.pop(ctx, p - 1);
              }
            },
            child: const Text('Go'),
          ),
        ],
      ),
    );
    if (picked != null) {
      _goToPdfPage(picked, pageCount);
    }
  }

  @override
  Widget build(BuildContext context) {
    final title = _book?['title'] as String? ?? 'Book Reader';
    final fmt = (_book?['format'] ?? '').toString().toLowerCase();
    final isPdf = fmt == 'pdf';
    final pageCount = (_content?['page_count'] as int?) ?? 0;

    return Scaffold(
      backgroundColor: _prefs.backgroundColor,
      appBar: AppBar(
        backgroundColor: _prefs.surfaceColor,
        foregroundColor: _prefs.textColor,
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 15)),
        actions: [
          if (!_loading && _error == null) ...[
            if (isPdf && pageCount > 0)
              TextButton(
                onPressed: () => _jumpToPageDialog(pageCount),
                child: Text(
                  '${_currentPage + 1} / $pageCount',
                  style: const TextStyle(color: Color(0xFF38BDF8), fontWeight: FontWeight.w700),
                ),
              ),
            IconButton(
              tooltip: 'Study & Contents',
              icon: const Icon(Icons.menu_book_outlined, size: 20),
              onPressed: () => showReaderStudySheet(
                context,
                api: widget.api,
                bookId: widget.bookId,
                isPdf: isPdf,
                tocItems: _tocItems,
                bookmarks: _bookmarks,
                annotations: _annotations,
                onJumpToPageOrChapter: (target) {
                  if (isPdf && pageCount > 0) {
                    _goToPdfPage(target, pageCount);
                  } else {
                    _goToChapter(target);
                  }
                },
                onRefreshStudyData: _loadStudyData,
              ),
            ),
            if (!widget.api.isReadOnly)
              IconButton(
                tooltip: _isCurrentLocationBookmarked ? 'Remove Bookmark' : 'Bookmark',
                icon: Icon(
                  _isCurrentLocationBookmarked ? Icons.bookmark : Icons.bookmark_border,
                  color: _isCurrentLocationBookmarked ? const Color(0xFF38BDF8) : _prefs.textColor,
                  size: 20,
                ),
                onPressed: _toggleBookmark,
              ),
            if (!widget.api.isReadOnly)
              IconButton(
                tooltip: 'Add Note',
                icon: const Icon(Icons.note_add_outlined, size: 20),
                onPressed: () => _promptCreateAnnotation(),
              ),
            IconButton(
              tooltip: 'Appearance',
              icon: const Icon(Icons.text_fields, size: 20),
              onPressed: () => showReaderAppearanceSheet(
                context,
                current: _prefs,
                isPdf: isPdf,
                onChanged: (next) => setState(() => _prefs = next),
              ),
            ),
          ],
          if (!widget.api.isReadOnly)
            IconButton(
              tooltip: 'Delete Book',
              icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
              onPressed: () async {
                final trashId = await widget.api.deleteBook(widget.bookId);
                if (context.mounted) {
                  Navigator.pop(context, {'trash_id': trashId, 'title': title});
                }
              },
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? _buildErrorState()
              : Column(
                  children: [
                    if (_resumeBannerText != null)
                      MaterialBanner(
                        backgroundColor: const Color(0xFF141417),
                        content: Text(_resumeBannerText!, style: const TextStyle(color: Colors.white, fontSize: 13)),
                        actions: [
                          TextButton(
                            onPressed: () => setState(() => _resumeBannerText = null),
                            child: const Text('Dismiss'),
                          ),
                          FilledButton(
                            onPressed: () {
                              final target = _resumeTargetPageOrChapter ?? 0;
                              setState(() => _resumeBannerText = null);
                              if (isPdf && pageCount > 0) {
                                _goToPdfPage(target, pageCount);
                              } else {
                                _goToChapter(target);
                              }
                            },
                            child: const Text('Resume'),
                          ),
                        ],
                      ),
                    Expanded(
                      child: isPdf
                          ? _buildPdfReader(pageCount)
                          : _buildTextOrEpubReader(),
                    ),
                  ],
                ),
    );
  }

  Widget _buildErrorState() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              _unavailableReason == 'drive_offline' ? Icons.usb_off : Icons.broken_image_outlined,
              color: Colors.amber,
              size: 48,
            ),
            const SizedBox(height: 12),
            Text(
              _error ?? 'Unable to open book',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white70, fontSize: 14),
            ),
            if (_unavailableReason == 'file_missing' && _book != null && !widget.api.isReadOnly) ...[
              const SizedBox(height: 16),
              FilledButton.icon(
                icon: const Icon(Icons.link),
                label: const Text('Relink Book File'),
                onPressed: () async {
                  final ok = await showRelinkBookDialog(context, api: widget.api, book: _book!);
                  if (ok) {
                    setState(() {
                      _loading = true;
                      _error = null;
                      _unavailableReason = null;
                    });
                    await _loadBook();
                  }
                },
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildTextOrEpubReader() {
    final chapterData = _chapters.isNotEmpty ? _chapterCache[_currentChapter] : null;
    final textContent = chapterData != null
        ? ((chapterData['content'] as String?) ?? '')
        : ((_content?['content'] as String?) ?? '');
    final chapterTitle = chapterData != null
        ? ((chapterData['title'] as String?) ?? 'Chapter ${_currentChapter + 1}')
        : null;

    return Column(
      children: [
        Expanded(
          child: _loadingChapter
              ? const Center(child: CircularProgressIndicator())
              : SingleChildScrollView(
                  controller: _textScrollCtrl,
                  padding: EdgeInsets.symmetric(horizontal: _prefs.margin, vertical: 18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (chapterTitle != null) ...[
                        Text(
                          chapterTitle,
                          style: TextStyle(
                            color: _prefs.textColor,
                            fontFamily: _prefs.flutterFontFamily,
                            fontSize: _prefs.fontSize + 4,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 14),
                      ],
                      SelectableText(
                        textContent,
                        style: TextStyle(
                          color: _prefs.textColor,
                          fontFamily: _prefs.flutterFontFamily,
                          fontSize: _prefs.fontSize,
                          height: _prefs.lineHeight,
                        ),
                        contextMenuBuilder: widget.api.isReadOnly
                            ? null
                            : (ctx, editableState) {
                                final items = editableState.contextMenuButtonItems;
                                final sel = editableState.textEditingValue.selection;
                                final selectedText = (sel.isValid && !sel.isCollapsed)
                                    ? editableState.textEditingValue.text.substring(sel.start, sel.end).trim()
                                    : '';
                                if (selectedText.isNotEmpty) {
                                  items.insert(
                                    0,
                                    ContextMenuButtonItem(
                                      label: 'Highlight & Note',
                                      onPressed: () {
                                        ContextMenuController.removeAny();
                                        _promptCreateAnnotation(prefilledText: selectedText);
                                      },
                                    ),
                                  );
                                }
                                return AdaptiveTextSelectionToolbar.buttonItems(
                                  anchors: editableState.contextMenuAnchors,
                                  buttonItems: items,
                                );
                              },
                      ),
                    ],
                  ),
                ),
        ),
        if (_chapters.isNotEmpty)
          Container(
            color: _prefs.surfaceColor,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: SafeArea(
              top: false,
              child: Row(
                children: [
                  IconButton(
                    icon: Icon(Icons.chevron_left, color: _prefs.textColor),
                    onPressed: _currentChapter > 0 ? () => _goToChapter(_currentChapter - 1) : null,
                  ),
                  Expanded(
                    child: Text(
                      'Chapter ${_currentChapter + 1} of ${_chapters.length}',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: _prefs.textColor.withValues(alpha: 0.8), fontSize: 13),
                    ),
                  ),
                  IconButton(
                    icon: Icon(Icons.chevron_right, color: _prefs.textColor),
                    onPressed: _currentChapter + 1 < _chapters.length ? () => _goToChapter(_currentChapter + 1) : null,
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildPdfReader(int pageCount) {
    if (pageCount <= 0) {
      return const Center(
        child: Text(
          'Unable to render PDF pages (PyMuPDF missing or empty PDF)',
          style: TextStyle(color: Colors.white54),
        ),
      );
    }

    Widget buildPdfPageImage(int idx) {
      return InteractiveViewer(
        minScale: 1.0,
        maxScale: 4.0,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: AuthNetworkImage(
                url: widget.api.bookPageUrl(widget.bookId, idx, scale: 1.6),
                api: widget.api,
                fit: BoxFit.contain,
                placeholder: (_, _) => const Center(child: CircularProgressIndicator()),
                errorWidget: (_, _, _) => const Center(
                  child: Text('Failed to load page', style: TextStyle(color: Colors.redAccent)),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Column(
      children: [
        Expanded(
          child: _prefs.pdfContinuous
              ? NotificationListener<ScrollNotification>(
                  onNotification: (notif) {
                    if (notif is ScrollUpdateNotification && _pdfContinuousCtrl.hasClients) {
                      final itemH = MediaQuery.sizeOf(context).height * 0.72;
                      final approxPage = (_pdfContinuousCtrl.offset / itemH).round().clamp(0, pageCount - 1);
                      if (approxPage != _currentPage) {
                        setState(() => _currentPage = approxPage);
                        _prefetchPdfPages(approxPage, pageCount);
                        unawaited(_saveCurrentProgress());
                      }
                    }
                    return false;
                  },
                  child: ListView.builder(
                    controller: _pdfContinuousCtrl,
                    itemCount: pageCount,
                    itemBuilder: (_, idx) => SizedBox(
                      height: MediaQuery.sizeOf(context).height * 0.72,
                      child: buildPdfPageImage(idx),
                    ),
                  ),
                )
              : PageView.builder(
                  controller: _pageCtrl,
                  itemCount: pageCount,
                  onPageChanged: (idx) {
                    setState(() => _currentPage = idx);
                    _prefetchPdfPages(idx, pageCount);
                    unawaited(_saveCurrentProgress());
                  },
                  itemBuilder: (_, idx) => buildPdfPageImage(idx),
                ),
        ),
        if (_showThumbStrip)
          Container(
            height: 108,
            color: _prefs.surfaceColor,
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              itemCount: pageCount,
              itemBuilder: (_, idx) {
                final selected = idx == _currentPage;
                return GestureDetector(
                  onTap: () => _goToPdfPage(idx, pageCount),
                  child: Container(
                    width: 66,
                    margin: const EdgeInsets.only(right: 8),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: selected ? const Color(0xFF38BDF8) : Colors.white24,
                        width: selected ? 2 : 1,
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        AuthNetworkImage(
                          url: widget.api.bookPageThumbUrl(widget.bookId, idx),
                          api: widget.api,
                          fit: BoxFit.cover,
                          errorWidget: (_, _, _) => Container(
                            color: const Color(0xFF1E1E24),
                            child: Center(
                              child: Text('${idx + 1}', style: const TextStyle(color: Colors.white54, fontSize: 11)),
                            ),
                          ),
                        ),
                        Positioned(
                          right: 4,
                          bottom: 3,
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.72),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              '${idx + 1}',
                              style: const TextStyle(color: Colors.white, fontSize: 9, fontWeight: FontWeight.w600),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        Container(
          color: _prefs.surfaceColor,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: SafeArea(
            top: false,
            child: Row(
              children: [
                IconButton(
                  tooltip: 'Page Thumbnails',
                  icon: Icon(
                    Icons.view_carousel_outlined,
                    color: _showThumbStrip ? const Color(0xFF38BDF8) : _prefs.textColor,
                  ),
                  onPressed: () => setState(() => _showThumbStrip = !_showThumbStrip),
                ),
                IconButton(
                  icon: Icon(Icons.chevron_left, color: _prefs.textColor),
                  onPressed: _currentPage > 0 ? () => _goToPdfPage(_currentPage - 1, pageCount) : null,
                ),
                Expanded(
                  child: Slider(
                    value: (_currentPage + 1).toDouble().clamp(1.0, pageCount.toDouble()),
                    min: 1,
                    max: pageCount.toDouble(),
                    onChanged: (v) {
                      final target = (v.round() - 1).clamp(0, pageCount - 1);
                      _goToPdfPage(target, pageCount);
                    },
                  ),
                ),
                IconButton(
                  icon: Icon(Icons.chevron_right, color: _prefs.textColor),
                  onPressed: _currentPage + 1 < pageCount ? () => _goToPdfPage(_currentPage + 1, pageCount) : null,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
