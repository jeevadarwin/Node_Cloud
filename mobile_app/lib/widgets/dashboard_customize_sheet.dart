import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../core/app_theme.dart';

class DashboardConfig {
  static const String prefKey = 'nodecloud_dashboard_layout_v1';

  static const List<String> defaultSectionOrder = [
    'storage',
    'drives',
    'quick_access',
    'continue',
    'recently_added',
    'transfers',
  ];

  static const Map<String, String> sectionLabels = {
    'storage': 'Storage Summary & Trend',
    'drives': 'Drive Cards',
    'quick_access': 'Quick Access Shortcuts',
    'continue': 'Continue Watching / Reading',
    'recently_added': 'Recently Added',
    'transfers': 'Active Transfers',
  };

  static const List<(String id, String label, IconData icon, Color color)> allQuickAccessOptions = [
    ('gallery', 'Gallery', Icons.photo_library_outlined, Color(0xFF38BDF8)),
    ('music', 'Music', Icons.music_note_outlined, Color(0xFF4ADE80)),
    ('videos', 'Videos', Icons.movie_outlined, Color(0xFFF43F5E)),
    ('files', 'Files', Icons.folder_outlined, Color(0xFFF59E0B)),
    ('books', 'Books', Icons.menu_book_outlined, Color(0xFF8B5CF6)),
    ('downloader', 'Downloader', Icons.download_for_offline_outlined, Color(0xFFEF4444)),
    ('sync', 'Sync', Icons.sync_outlined, Color(0xFFA855F7)),
    ('trash', 'Trash', Icons.delete_outline, Color(0xFFF59E0B)),
    ('duplicates', 'Duplicates', Icons.auto_fix_high_outlined, Color(0xFF38BDF8)),
    ('health', 'Storage Health', Icons.health_and_safety_outlined, Color(0xFF4ADE80)),
    ('transfers', 'Transfers', Icons.swap_vert_rounded, Color(0xFF06B6D4)),
  ];

  static const List<String> defaultQuickAccess = ['gallery', 'music', 'videos', 'files'];

  String driveLayout; // compact | expanded
  List<String> sectionOrder;
  Set<String> hiddenSections;
  List<String> quickAccessIds;

  DashboardConfig({
    this.driveLayout = 'expanded',
    List<String>? sectionOrder,
    Set<String>? hiddenSections,
    List<String>? quickAccessIds,
  })  : sectionOrder = sectionOrder ?? List<String>.from(defaultSectionOrder),
        hiddenSections = hiddenSections ?? <String>{},
        quickAccessIds = quickAccessIds ?? List<String>.from(defaultQuickAccess);

  DashboardConfig copy() => DashboardConfig(
        driveLayout: driveLayout,
        sectionOrder: List<String>.from(sectionOrder),
        hiddenSections: Set<String>.from(hiddenSections),
        quickAccessIds: List<String>.from(quickAccessIds),
      );

  Map<String, dynamic> toJson() => {
        'driveLayout': driveLayout,
        'sectionOrder': sectionOrder,
        'hiddenSections': hiddenSections.toList(),
        'quickAccessIds': quickAccessIds,
      };

  factory DashboardConfig.fromJson(Map<String, dynamic> j) {
    final rawOrder = (j['sectionOrder'] as List<dynamic>? ?? [])
        .map((e) => e.toString())
        .where(defaultSectionOrder.contains)
        .toList();
    for (final s in defaultSectionOrder) {
      if (!rawOrder.contains(s)) rawOrder.add(s);
    }
    final validQa = allQuickAccessOptions.map((o) => o.$1).toSet();
    final rawQa = (j['quickAccessIds'] as List<dynamic>? ?? [])
        .map((e) => e.toString())
        .where(validQa.contains)
        .toList();
    final dl = j['driveLayout'] == 'compact' ? 'compact' : 'expanded';
    return DashboardConfig(
      driveLayout: dl,
      sectionOrder: rawOrder,
      hiddenSections: (j['hiddenSections'] as List<dynamic>? ?? []).map((e) => e.toString()).toSet(),
      quickAccessIds: rawQa.length >= 2 ? rawQa.take(8).toList() : List<String>.from(defaultQuickAccess),
    );
  }

  static Future<DashboardConfig> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(prefKey);
      if (raw != null && raw.isNotEmpty) {
        return DashboardConfig.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      }
    } catch (_) {}
    return DashboardConfig();
  }

  Future<void> save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(prefKey, jsonEncode(toJson()));
    } catch (_) {}
  }
}

Future<DashboardConfig?> showDashboardCustomizeSheet(
  BuildContext context,
  DashboardConfig current,
) {
  final working = current.copy();
  return showModalBottomSheet<DashboardConfig>(
    context: context,
    isScrollControlled: true,
    backgroundColor: const Color(0xFF101014),
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setModalState) => SafeArea(
        child: DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.78,
          minChildSize: 0.5,
          maxChildSize: 0.92,
          builder: (_, scrollCtrl) => Padding(
            padding: const EdgeInsets.fromLTRB(18, 12, 18, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Text('Customize Dashboard', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
                    const Spacer(),
                    TextButton(
                      onPressed: () {
                        setModalState(() {
                          working.driveLayout = 'expanded';
                          working.sectionOrder = List<String>.from(DashboardConfig.defaultSectionOrder);
                          working.hiddenSections.clear();
                          working.quickAccessIds = List<String>.from(DashboardConfig.defaultQuickAccess);
                        });
                      },
                      child: const Text('Reset to Default'),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                const Text('DRIVE CARDS LAYOUT', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: Colors.white54)),
                const SizedBox(height: 8),
                SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(value: 'compact', label: Text('Compact Pills'), icon: Icon(Icons.view_agenda_outlined, size: 16)),
                    ButtonSegment(value: 'expanded', label: Text('Expanded Cards'), icon: Icon(Icons.credit_card_outlined, size: 16)),
                  ],
                  selected: {working.driveLayout},
                  onSelectionChanged: (sel) => setModalState(() => working.driveLayout = sel.first),
                ),
                const SizedBox(height: 16),
                Text(
                  'QUICK ACCESS SHORTCUTS (${working.quickAccessIds.length}/8)',
                  style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: Colors.white54),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: DashboardConfig.allQuickAccessOptions.map((opt) {
                    final selected = working.quickAccessIds.contains(opt.$1);
                    return FilterChip(
                      selected: selected,
                      avatar: Icon(opt.$3, size: 15, color: opt.$4),
                      label: Text(opt.$2, style: const TextStyle(fontSize: 12)),
                      onSelected: (v) {
                        setModalState(() {
                          if (v) {
                            if (working.quickAccessIds.length < 8) {
                              working.quickAccessIds.add(opt.$1);
                            }
                          } else if (working.quickAccessIds.length > 2) {
                            working.quickAccessIds.remove(opt.$1);
                          }
                        });
                      },
                    );
                  }).toList(),
                ),
                const SizedBox(height: 16),
                const Text('SECTION ORDER & VISIBILITY', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: Colors.white54)),
                const SizedBox(height: 6),
                Expanded(
                  child: ReorderableListView.builder(
                    scrollController: scrollCtrl,
                    itemCount: working.sectionOrder.length,
                    onReorderItem: (oldIndex, newIndex) {
                      setModalState(() {
                        final item = working.sectionOrder.removeAt(oldIndex);
                        working.sectionOrder.insert(newIndex, item);
                      });
                    },
                    itemBuilder: (_, idx) {
                      final id = working.sectionOrder[idx];
                      final visible = !working.hiddenSections.contains(id);
                      return ListTile(
                        key: ValueKey(id),
                        dense: true,
                        leading: const Icon(Icons.drag_handle, color: Colors.white54),
                        title: Text(DashboardConfig.sectionLabels[id] ?? id),
                        trailing: Switch(
                          value: visible,
                          activeThumbColor: AppColors.accent,
                          onChanged: (v) {
                            setModalState(() {
                              if (v) {
                                working.hiddenSections.remove(id);
                              } else {
                                working.hiddenSections.add(id);
                              }
                            });
                          },
                        ),
                      );
                    },
                  ),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: () => Navigator.pop(ctx, working),
                    child: const Text('Apply Layout'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
