import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/api_client.dart';

class ReaderPreferences {
  static const String prefsKey = 'nodecloud_reader_prefs_v1';

  final String theme; // dark | amoled | sepia | paper
  final String fontFamily; // sans | serif | mono
  final double fontSize; // 14..28
  final double lineHeight; // 1.2..2.0
  final double margin; // 12 | 20 | 32
  final bool pdfContinuous;

  const ReaderPreferences({
    this.theme = 'dark',
    this.fontFamily = 'sans',
    this.fontSize = 16.0,
    this.lineHeight = 1.6,
    this.margin = 20.0,
    this.pdfContinuous = false,
  });

  Color get backgroundColor {
    switch (theme) {
      case 'amoled':
        return Colors.black;
      case 'sepia':
        return const Color(0xFFF4ECD8);
      case 'paper':
        return const Color(0xFFFAFAFA);
      case 'dark':
      default:
        return const Color(0xFF09090B);
    }
  }

  Color get textColor {
    switch (theme) {
      case 'sepia':
        return const Color(0xFF3E3022);
      case 'paper':
        return const Color(0xFF18181B);
      case 'amoled':
      case 'dark':
      default:
        return const Color(0xFFF4F4F5);
    }
  }

  Color get surfaceColor {
    switch (theme) {
      case 'sepia':
        return const Color(0xFFE9DFC4);
      case 'paper':
        return const Color(0xFFEDEDEF);
      case 'amoled':
        return const Color(0xFF0B0B0D);
      case 'dark':
      default:
        return const Color(0xFF141417);
    }
  }

  String? get flutterFontFamily {
    switch (fontFamily) {
      case 'serif':
        return 'serif';
      case 'mono':
        return 'monospace';
      case 'sans':
      default:
        return null;
    }
  }

  ReaderPreferences copyWith({
    String? theme,
    String? fontFamily,
    double? fontSize,
    double? lineHeight,
    double? margin,
    bool? pdfContinuous,
  }) {
    return ReaderPreferences(
      theme: theme ?? this.theme,
      fontFamily: fontFamily ?? this.fontFamily,
      fontSize: fontSize ?? this.fontSize,
      lineHeight: lineHeight ?? this.lineHeight,
      margin: margin ?? this.margin,
      pdfContinuous: pdfContinuous ?? this.pdfContinuous,
    );
  }

  Map<String, dynamic> toJson() => {
        'theme': theme,
        'fontFamily': fontFamily,
        'fontSize': fontSize,
        'lineHeight': lineHeight,
        'margin': margin,
        'pdfContinuous': pdfContinuous,
      };

  static ReaderPreferences fromJson(Map<String, dynamic> json) {
    return ReaderPreferences(
      theme: (json['theme'] as String?) ?? 'dark',
      fontFamily: (json['fontFamily'] as String?) ?? 'sans',
      fontSize: ((json['fontSize'] as num?)?.toDouble() ?? 16.0).clamp(14.0, 28.0),
      lineHeight: ((json['lineHeight'] as num?)?.toDouble() ?? 1.6).clamp(1.2, 2.0),
      margin: ((json['margin'] as num?)?.toDouble() ?? 20.0),
      pdfContinuous: (json['pdfContinuous'] as bool?) ?? false,
    );
  }

  static Future<ReaderPreferences> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(prefsKey);
      if (raw != null && raw.isNotEmpty) {
        return fromJson(jsonDecode(raw) as Map<String, dynamic>);
      }
    } catch (_) {}
    return const ReaderPreferences();
  }

  Future<void> save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(prefsKey, jsonEncode(toJson()));
    } catch (_) {}
  }
}

Future<void> showReaderAppearanceSheet(
  BuildContext context, {
  required ReaderPreferences current,
  required bool isPdf,
  required ValueChanged<ReaderPreferences> onChanged,
}) async {
  var state = current;
  await showModalBottomSheet<void>(
    context: context,
    backgroundColor: const Color(0xFF141417),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setModalState) {
        void update(ReaderPreferences next) {
          setModalState(() => state = next);
          onChanged(next);
          next.save();
        }

        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 14, 18, 20),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Text(
                        'Reader Appearance',
                        style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700),
                      ),
                      const Spacer(),
                      IconButton(
                        icon: const Icon(Icons.close, color: Colors.white54, size: 20),
                        onPressed: () => Navigator.pop(ctx),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  const Text('Theme', style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      for (final opt in [
                        ('dark', 'Dark', const Color(0xFF09090B), Colors.white),
                        ('amoled', 'AMOLED', Colors.black, Colors.white),
                        ('sepia', 'Sepia', const Color(0xFFF4ECD8), const Color(0xFF3E3022)),
                        ('paper', 'Paper', const Color(0xFFFAFAFA), const Color(0xFF18181B)),
                      ])
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: GestureDetector(
                              onTap: () => update(state.copyWith(theme: opt.$1)),
                              child: Container(
                                padding: const EdgeInsets.symmetric(vertical: 10),
                                decoration: BoxDecoration(
                                  color: opt.$3,
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: state.theme == opt.$1 ? const Color(0xFF38BDF8) : Colors.white24,
                                    width: state.theme == opt.$1 ? 2 : 1,
                                  ),
                                ),
                                alignment: Alignment.center,
                                child: Text(
                                  opt.$2,
                                  style: TextStyle(color: opt.$4, fontSize: 12, fontWeight: FontWeight.w600),
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                  if (isPdf) ...[
                    const SizedBox(height: 16),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Continuous Vertical Scroll', style: TextStyle(color: Colors.white, fontSize: 14)),
                      subtitle: const Text(
                        'Scroll smoothly across pages instead of swiping',
                        style: TextStyle(color: Colors.white54, fontSize: 12),
                      ),
                      value: state.pdfContinuous,
                      onChanged: (v) => update(state.copyWith(pdfContinuous: v)),
                    ),
                  ] else ...[
                    const SizedBox(height: 16),
                    const Text('Font Family', style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 8),
                    SegmentedButton<String>(
                      segments: const [
                        ButtonSegment(value: 'sans', label: Text('Sans')),
                        ButtonSegment(value: 'serif', label: Text('Serif')),
                        ButtonSegment(value: 'mono', label: Text('Mono')),
                      ],
                      selected: {state.fontFamily},
                      onSelectionChanged: (s) => update(state.copyWith(fontFamily: s.first)),
                    ),
                    const SizedBox(height: 14),
                    Row(
                      children: [
                        const Text('Font Size', style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w600)),
                        const Spacer(),
                        Text('${state.fontSize.round()} pt', style: const TextStyle(color: Color(0xFF38BDF8), fontSize: 12)),
                      ],
                    ),
                    Slider(
                      value: state.fontSize,
                      min: 14,
                      max: 28,
                      divisions: 14,
                      onChanged: (v) => update(state.copyWith(fontSize: v)),
                    ),
                    Row(
                      children: [
                        const Text('Line Height', style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w600)),
                        const Spacer(),
                        Text(state.lineHeight.toStringAsFixed(1), style: const TextStyle(color: Color(0xFF38BDF8), fontSize: 12)),
                      ],
                    ),
                    Slider(
                      value: state.lineHeight,
                      min: 1.2,
                      max: 2.0,
                      divisions: 8,
                      onChanged: (v) => update(state.copyWith(lineHeight: v)),
                    ),
                    const Text('Margins', style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 8),
                    SegmentedButton<double>(
                      segments: const [
                        ButtonSegment(value: 12.0, label: Text('Compact')),
                        ButtonSegment(value: 20.0, label: Text('Normal')),
                        ButtonSegment(value: 32.0, label: Text('Wide')),
                      ],
                      selected: {state.margin},
                      onSelectionChanged: (s) => update(state.copyWith(margin: s.first)),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    ),
  );
}

Color _annotationColor(String name) {
  switch (name) {
    case 'green':
      return const Color(0xFF22C55E);
    case 'blue':
      return const Color(0xFF38BDF8);
    case 'pink':
      return const Color(0xFFF472B6);
    case 'amber':
    default:
      return const Color(0xFFF59E0B);
  }
}

Future<void> showReaderStudySheet(
  BuildContext context, {
  required CloudApiClient api,
  required int bookId,
  required bool isPdf,
  required List<Map<String, dynamic>> tocItems,
  required List<Map<String, dynamic>> bookmarks,
  required List<Map<String, dynamic>> annotations,
  required ValueChanged<int> onJumpToPageOrChapter,
  required VoidCallback onRefreshStudyData,
}) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: const Color(0xFF141417),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (ctx) => DefaultTabController(
      length: 3,
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.7,
        minChildSize: 0.4,
        maxChildSize: 0.92,
        builder: (ctx, scrollCtrl) => Column(
          children: [
            const SizedBox(height: 8),
            Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(color: Colors.white24, borderRadius: BorderRadius.circular(2)),
            ),
            const TabBar(
              labelColor: Color(0xFF38BDF8),
              unselectedLabelColor: Colors.white60,
              indicatorColor: Color(0xFF38BDF8),
              tabs: [
                Tab(text: 'Contents'),
                Tab(text: 'Bookmarks'),
                Tab(text: 'Highlights'),
              ],
            ),
            Expanded(
              child: TabBarView(
                children: [
                  // Contents / TOC
                  tocItems.isEmpty
                      ? const Center(
                          child: Text('No table of contents available', style: TextStyle(color: Colors.white54)),
                        )
                      : ListView.separated(
                          controller: scrollCtrl,
                          padding: const EdgeInsets.all(12),
                          itemCount: tocItems.length,
                          separatorBuilder: (_, _) => const Divider(color: Colors.white10, height: 1),
                          itemBuilder: (_, i) {
                            final item = tocItems[i];
                            final title = (item['title'] as String?) ?? 'Section ${i + 1}';
                            final level = (item['level'] as int?) ?? 1;
                            final target = isPdf
                                ? ((item['page'] as int?) ?? 0)
                                : ((item['chapter_index'] as int?) ?? (item['index'] as int?) ?? i);
                            return ListTile(
                              contentPadding: EdgeInsets.only(left: (level - 1) * 14.0 + 8, right: 8),
                              title: Text(title, style: const TextStyle(color: Colors.white, fontSize: 13)),
                              trailing: Text(
                                isPdf ? 'p.${((item['page'] as int?) ?? 0) + 1}' : 'Ch.${target + 1}',
                                style: const TextStyle(color: Colors.white54, fontSize: 12),
                              ),
                              onTap: () {
                                Navigator.pop(ctx);
                                onJumpToPageOrChapter(target < 0 ? 0 : target);
                              },
                            );
                          },
                        ),
                  // Bookmarks
                  bookmarks.isEmpty
                      ? const Center(
                          child: Text('No bookmarks yet', style: TextStyle(color: Colors.white54)),
                        )
                      : ListView.separated(
                          controller: scrollCtrl,
                          padding: const EdgeInsets.all(12),
                          itemCount: bookmarks.length,
                          separatorBuilder: (_, _) => const Divider(color: Colors.white10, height: 1),
                          itemBuilder: (_, i) {
                            final bm = bookmarks[i];
                            final id = bm['id'] as int;
                            final page = (bm['page_number'] as int?) ?? 1;
                            final ch = (bm['chapter_index'] as int?) ?? 0;
                            final label = (bm['label'] as String?) ?? '';
                            return ListTile(
                              leading: const Icon(Icons.bookmark, color: Color(0xFF38BDF8), size: 20),
                              title: Text(
                                label.isNotEmpty
                                    ? label
                                    : (isPdf ? 'Page $page' : 'Chapter ${ch + 1}'),
                                style: const TextStyle(color: Colors.white, fontSize: 13),
                              ),
                              subtitle: Text(
                                isPdf ? 'Page $page' : 'Chapter ${ch + 1}',
                                style: const TextStyle(color: Colors.white54, fontSize: 11),
                              ),
                              trailing: api.isReadOnly
                                  ? null
                                  : IconButton(
                                      icon: const Icon(Icons.delete_outline, color: Colors.redAccent, size: 18),
                                      onPressed: () async {
                                        await api.deleteBookBookmark(bookId, id);
                                        onRefreshStudyData();
                                        if (ctx.mounted) Navigator.pop(ctx);
                                      },
                                    ),
                              onTap: () {
                                Navigator.pop(ctx);
                                onJumpToPageOrChapter(isPdf ? (page - 1).clamp(0, 999999) : ch);
                              },
                            );
                          },
                        ),
                  // Highlights & Notes
                  annotations.isEmpty
                      ? const Center(
                          child: Text('No highlights or notes yet', style: TextStyle(color: Colors.white54)),
                        )
                      : ListView.separated(
                          controller: scrollCtrl,
                          padding: const EdgeInsets.all(12),
                          itemCount: annotations.length,
                          separatorBuilder: (_, _) => const Divider(color: Colors.white10, height: 1),
                          itemBuilder: (_, i) {
                            final ann = annotations[i];
                            final id = ann['id'] as int;
                            final colorName = (ann['color'] as String?) ?? 'amber';
                            final badgeColor = _annotationColor(colorName);
                            final selected = (ann['selected_text'] as String?) ?? '';
                            final note = (ann['note'] as String?) ?? '';
                            final page = (ann['page_number'] as int?) ?? 1;
                            final ch = (ann['chapter_index'] as int?) ?? 0;
                            return ListTile(
                              leading: Container(
                                width: 10,
                                height: 32,
                                decoration: BoxDecoration(
                                  color: badgeColor,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                              title: Text(
                                selected.isNotEmpty ? '"$selected"' : (note.isNotEmpty ? note : 'Note'),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(color: Colors.white, fontSize: 13),
                              ),
                              subtitle: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  if (selected.isNotEmpty && note.isNotEmpty)
                                    Padding(
                                      padding: const EdgeInsets.only(top: 2),
                                      child: Text(note, style: const TextStyle(color: Colors.white70, fontSize: 12)),
                                    ),
                                  Text(
                                    isPdf ? 'Page $page' : 'Chapter ${ch + 1}',
                                    style: const TextStyle(color: Colors.white54, fontSize: 11),
                                  ),
                                ],
                              ),
                              trailing: api.isReadOnly
                                  ? null
                                  : Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        IconButton(
                                          icon: const Icon(Icons.edit_outlined, color: Colors.white70, size: 18),
                                          onPressed: () async {
                                            final ctrl = TextEditingController(text: note);
                                            var pickedColor = colorName;
                                            final saved = await showDialog<bool>(
                                              context: ctx,
                                              builder: (dctx) => StatefulBuilder(
                                                builder: (dctx, setDState) => AlertDialog(
                                                  backgroundColor: const Color(0xFF141417),
                                                  title: const Text('Edit Note', style: TextStyle(color: Colors.white, fontSize: 16)),
                                                  content: Column(
                                                    mainAxisSize: MainAxisSize.min,
                                                    children: [
                                                      TextField(
                                                        controller: ctrl,
                                                        maxLines: 3,
                                                        style: const TextStyle(color: Colors.white),
                                                        decoration: const InputDecoration(
                                                          hintText: 'Note...',
                                                          hintStyle: TextStyle(color: Colors.white54),
                                                        ),
                                                      ),
                                                      const SizedBox(height: 12),
                                                      Row(
                                                        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                                                        children: ['amber', 'green', 'blue', 'pink'].map((c) {
                                                          return GestureDetector(
                                                            onTap: () => setDState(() => pickedColor = c),
                                                            child: CircleAvatar(
                                                              radius: 14,
                                                              backgroundColor: _annotationColor(c),
                                                              child: pickedColor == c
                                                                  ? const Icon(Icons.check, size: 16, color: Colors.black)
                                                                  : null,
                                                            ),
                                                          );
                                                        }).toList(),
                                                      ),
                                                    ],
                                                  ),
                                                  actions: [
                                                    TextButton(onPressed: () => Navigator.pop(dctx, false), child: const Text('Cancel')),
                                                    FilledButton(onPressed: () => Navigator.pop(dctx, true), child: const Text('Save')),
                                                  ],
                                                ),
                                              ),
                                            );
                                            if (saved == true) {
                                              await api.updateBookAnnotation(
                                                bookId,
                                                id,
                                                note: ctrl.text.trim(),
                                                color: pickedColor,
                                              );
                                              onRefreshStudyData();
                                              if (ctx.mounted) Navigator.pop(ctx);
                                            }
                                          },
                                        ),
                                        IconButton(
                                          icon: const Icon(Icons.delete_outline, color: Colors.redAccent, size: 18),
                                          onPressed: () async {
                                            await api.deleteBookAnnotation(bookId, id);
                                            onRefreshStudyData();
                                            if (ctx.mounted) Navigator.pop(ctx);
                                          },
                                        ),
                                      ],
                                    ),
                              onTap: () {
                                Navigator.pop(ctx);
                                onJumpToPageOrChapter(isPdf ? (page - 1).clamp(0, 999999) : ch);
                              },
                            );
                          },
                        ),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

Future<void> showBooksAnalyticsSheet(BuildContext context, CloudApiClient api) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: const Color(0xFF141417),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (ctx) => FutureBuilder<Map<String, dynamic>>(
      future: api.getBooksAnalytics(),
      builder: (ctx, snap) {
        if (snap.connectionState == ConnectionState.waiting) {
          return const SizedBox(height: 240, child: Center(child: CircularProgressIndicator()));
        }
        if (snap.hasError) {
          return SizedBox(
            height: 200,
            child: Center(
              child: Text('Failed to load reading stats: ${snap.error}', style: const TextStyle(color: Colors.redAccent)),
            ),
          );
        }
        final data = snap.data ?? {};
        final totalHours = ((data['total_read_seconds'] as num?)?.toDouble() ?? 0.0) / 3600.0;
        final completed = (data['books_completed'] as int?) ?? 0;
        final inProgress = (data['books_in_progress'] as int?) ?? 0;
        final activeDays = (data['active_days_30d'] as int?) ?? 0;
        final recent = (data['book_stats'] as List?) ?? [];

        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 16, 18, 22),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.auto_graph, color: Color(0xFF38BDF8), size: 20),
                    const SizedBox(width: 8),
                    const Text(
                      'Reading Analytics',
                      style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700),
                    ),
                    const Spacer(),
                    IconButton(
                      icon: const Icon(Icons.close, color: Colors.white54, size: 20),
                      onPressed: () => Navigator.pop(ctx),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    _statPill('Hours Read', totalHours.toStringAsFixed(1)),
                    const SizedBox(width: 8),
                    _statPill('Completed', '$completed'),
                    const SizedBox(width: 8),
                    _statPill('In Progress', '$inProgress'),
                    const SizedBox(width: 8),
                    _statPill('Active Days', '$activeDays'),
                  ],
                ),
                const SizedBox(height: 16),
                const Text(
                  'Recent Books',
                  style: TextStyle(color: Colors.white70, fontSize: 13, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                if (recent.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 16),
                    child: Text('No reading activity recorded yet.', style: TextStyle(color: Colors.white54, fontSize: 12)),
                  )
                else
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 280),
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: recent.length,
                      itemBuilder: (_, i) {
                        final b = recent[i] as Map<String, dynamic>;
                        final pct = ((b['progress_pct'] as num?)?.toDouble() ?? 0.0).clamp(0.0, 100.0);
                        final mins = (((b['total_read_seconds'] as num?)?.toInt() ?? 0) / 60).round();
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      (b['title'] as String?) ?? 'Book',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600),
                                    ),
                                  ),
                                  Text(
                                    '${pct.toStringAsFixed(0)}% • ${mins}m',
                                    style: const TextStyle(color: Colors.white54, fontSize: 11),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              ClipRRect(
                                borderRadius: BorderRadius.circular(4),
                                child: LinearProgressIndicator(
                                  value: pct / 100.0,
                                  minHeight: 5,
                                  backgroundColor: Colors.white12,
                                  valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFF38BDF8)),
                                ),
                              ),
                            ],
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

Widget _statPill(String label, String value) {
  return Expanded(
    child: Container(
      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
      decoration: BoxDecoration(
        color: const Color(0xFF1E1E24),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white10),
      ),
      child: Column(
        children: [
          Text(value, style: const TextStyle(color: Color(0xFF38BDF8), fontSize: 16, fontWeight: FontWeight.w700)),
          const SizedBox(height: 2),
          Text(label, style: const TextStyle(color: Colors.white60, fontSize: 10), textAlign: TextAlign.center),
        ],
      ),
    ),
  );
}

Future<bool> showRelinkBookDialog(
  BuildContext context, {
  required CloudApiClient api,
  required Map<String, dynamic> book,
}) async {
  final bookId = book['id'] as int;
  final title = (book['title'] as String?) ?? 'Missing Book';
  final driveCtrl = TextEditingController(text: (book['drive'] as String?) ?? '');
  final pathCtrl = TextEditingController(text: (book['file_path'] as String?) ?? '');
  bool relinked = false;

  await showDialog<void>(
    context: context,
    builder: (ctx) => FutureBuilder<Map<String, dynamic>>(
      future: api.getBookRelinkCandidates(bookId),
      builder: (ctx, snap) {
        final candidates = (snap.data?['candidates'] as List?) ?? [];
        return AlertDialog(
          backgroundColor: const Color(0xFF141417),
          title: Text('Relink "$title"', style: const TextStyle(color: Colors.white, fontSize: 16)),
          content: SizedBox(
            width: 420,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'The original file could not be found on disk. Pick a matching file or enter its new drive and path:',
                    style: TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                  const SizedBox(height: 12),
                  if (snap.connectionState == ConnectionState.waiting)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 12),
                      child: Center(child: CircularProgressIndicator()),
                    )
                  else if (candidates.isNotEmpty) ...[
                    const Text('Suggested Matches', style: TextStyle(color: Color(0xFF38BDF8), fontSize: 12, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 6),
                    for (final c in candidates)
                      Card(
                        color: const Color(0xFF1E1E24),
                        child: ListTile(
                          dense: true,
                          title: Text(
                            '${c['drive']}: ${c['rel_path']}',
                            style: const TextStyle(color: Colors.white, fontSize: 12),
                          ),
                          subtitle: (c['exact_hash_match'] == true)
                              ? const Text('Exact file hash match', style: TextStyle(color: Color(0xFF22C55E), fontSize: 11))
                              : const Text('Filename match', style: TextStyle(color: Colors.white54, fontSize: 11)),
                          trailing: FilledButton(
                            onPressed: () async {
                              try {
                                await api.relinkBook(bookId, c['drive'] as String, c['rel_path'] as String);
                                relinked = true;
                                if (ctx.mounted) Navigator.pop(ctx);
                              } catch (e) {
                                if (ctx.mounted) {
                                  ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(content: Text('$e')));
                                }
                              }
                            },
                            child: const Text('Use'),
                          ),
                        ),
                      ),
                    const SizedBox(height: 12),
                  ],
                  TextField(
                    controller: driveCtrl,
                    style: const TextStyle(color: Colors.white, fontSize: 13),
                    decoration: const InputDecoration(
                      labelText: 'Drive (e.g. SSD_A)',
                      labelStyle: TextStyle(color: Colors.white54),
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: pathCtrl,
                    style: const TextStyle(color: Colors.white, fontSize: 13),
                    decoration: const InputDecoration(
                      labelText: 'Relative Path (e.g. Books/book.pdf)',
                      labelStyle: TextStyle(color: Colors.white54),
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            FilledButton(
              onPressed: () async {
                try {
                  await api.relinkBook(bookId, driveCtrl.text.trim(), pathCtrl.text.trim());
                  relinked = true;
                  if (ctx.mounted) Navigator.pop(ctx);
                } catch (e) {
                  if (ctx.mounted) {
                    ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(content: Text('$e')));
                  }
                }
              },
              child: const Text('Relink'),
            ),
          ],
        );
      },
    ),
  );
  return relinked;
}
