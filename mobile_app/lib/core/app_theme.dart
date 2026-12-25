import 'package:flutter/material.dart';

class AppColors {
  static const Color accent = Color(0xFF38BDF8);
  static const Color accentLight = Color(0xFF0284C7);
  static const Color green = Color(0xFF4ADE80);
  static const Color darkSurface = Color(0xFF141417);
  static const Color lightSurface = Color(0xFFF4F4F5);

  static const Map<String, Color> bgColors = {
    'obsidian': Color(0xFF09090B),
    'black': Color(0xFF000000),
    'slate': Color(0xFF0B1120),
    'midnight': Color(0xFF110D1A),
  };

  static const List<(String, String, Color)> bgChoices = [
    ('obsidian', 'Obsidian', Color(0xFF09090B)),
    ('black', 'Pure Black', Color(0xFF000000)),
    ('slate', 'Deep Slate', Color(0xFF0B1120)),
    ('midnight', 'Midnight', Color(0xFF110D1A)),
  ];

  static Color mutedBg(bool isDark) =>
      isDark ? const Color(0xFF1C1C21) : const Color(0xFFF4F4F5);

  static Color mutedFg(bool isDark) =>
      isDark ? const Color(0xFF8E8E93) : const Color(0xFF71717A);

  static ThemeData buildDarkTheme(String bgStyle) {
    final darkBg = bgColors[bgStyle] ?? const Color(0xFF09090B);
    return ThemeData(
      brightness: Brightness.dark,
      scaffoldBackgroundColor: darkBg,
      colorScheme: const ColorScheme.dark(
        primary: accent,
        surface: darkSurface,
      ),
      useMaterial3: true,
    );
  }

  static ThemeData buildLightTheme() {
    return ThemeData(
      brightness: Brightness.light,
      scaffoldBackgroundColor: Colors.white,
      colorScheme: const ColorScheme.light(
        primary: accentLight,
        surface: lightSurface,
      ),
      useMaterial3: true,
    );
  }
}

class AppFormatters {
  static String fmtBytes(int b) {
    if (b < 1024) return '$b B';
    if (b < 1048576) return '${(b / 1024).toStringAsFixed(1)} KB';
    if (b < 1073741824) return '${(b / 1048576).toStringAsFixed(1)} MB';
    return '${(b / 1073741824).toStringAsFixed(2)} GB';
  }

  static String fmtSec(int? sec) {
    if (sec == null || sec < 60) return '${sec ?? 0}s';
    final m = sec ~/ 60;
    if (m < 60) return '${m}m';
    return '${m ~/ 60}h ${m % 60}m';
  }

  static String fmtTrackDur(dynamic secRaw) {
    final sec = (secRaw as num?)?.round() ?? 0;
    if (sec <= 0) return '';
    final m = sec ~/ 60;
    final s = sec % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  static String fmtTotalPlaylistDur(List<dynamic> tracks) {
    int totalSec = 0;
    for (final t in tracks) {
      totalSec += ((t['duration'] as num?) ?? 0).round();
    }
    if (totalSec <= 0) return '';
    final hours = totalSec ~/ 3600;
    final mins = (totalSec % 3600) ~/ 60;
    if (hours > 0) return '$hours hr $mins min';
    return '$mins min';
  }

  static List<dynamic> sortedTracks(List<dynamic> src, String mode) {
    final list = List<dynamic>.from(src);
    if (mode == 'title') {
      list.sort((a, b) => (a['title'] ?? '').toString().toLowerCase().compareTo((b['title'] ?? '').toString().toLowerCase()));
    } else if (mode == 'artist') {
      list.sort((a, b) => (a['artist'] ?? '').toString().toLowerCase().compareTo((b['artist'] ?? '').toString().toLowerCase()));
    } else if (mode == 'duration') {
      list.sort((a, b) => ((b['duration'] as num?) ?? 0).compareTo((a['duration'] as num?) ?? 0));
    } else if (mode == 'plays') {
      list.sort((a, b) => ((b['plays'] as num?) ?? 0).compareTo((a['plays'] as num?) ?? 0));
    }
    return list;
  }
}
