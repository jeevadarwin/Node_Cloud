import 'package:flutter/material.dart';
import '../core/app_theme.dart';
import '../services/api_client.dart';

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
  final VoidCallback onAutoDiscover;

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
    required this.onAutoDiscover,
  });

  @override
  Widget build(BuildContext context) {
    return ListView(
      key: const ValueKey('settings'),
      padding: const EdgeInsets.fromLTRB(18, 4, 18, 28),
      children: [
        Row(
          children: [
            IconButton(
              icon: const Icon(Icons.arrow_back),
              onPressed: onBack,
            ),
            const Text('Settings', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
          ],
        ),
        const SizedBox(height: 12),
        Text('INTERFACE', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: mutedFg, letterSpacing: 1.1)),
        const SizedBox(height: 8),
        Container(
          decoration: BoxDecoration(color: mutedBg, borderRadius: BorderRadius.circular(18)),
          child: Column(
            children: [
              SwitchListTile(
                secondary: Icon(isDark ? Icons.dark_mode_outlined : Icons.light_mode_outlined),
                title: const Text('Dark Theme', style: TextStyle(fontWeight: FontWeight.w600)),
                subtitle: Text(isDark ? 'Dark mode enabled' : 'Light mode enabled', style: TextStyle(fontSize: 12, color: mutedFg)),
                value: isDark,
                onChanged: (_) => onToggleTheme(),
              ),
              const Divider(height: 1, indent: 16, endIndent: 16),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Background', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 14)),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: AppColors.bgChoices.map((c) {
                        final selected = bgStyle == c.$1;
                        return ChoiceChip(
                          avatar: CircleAvatar(backgroundColor: c.$3, radius: 8),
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
        Text('SERVER', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: mutedFg, letterSpacing: 1.1)),
        const SizedBox(height: 8),
        Container(
          decoration: BoxDecoration(color: mutedBg, borderRadius: BorderRadius.circular(18)),
          child: Column(
            children: [
              ListTile(
                leading: const Icon(Icons.dns_outlined),
                title: const Text('Server & API Token', style: TextStyle(fontWeight: FontWeight.w600)),
                subtitle: Text(
                  '${api.baseUrl} • ${api.apiToken.isNotEmpty ? "Token set" : "No token"}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: mutedFg),
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: onOpenServerDialog,
              ),
              const Divider(height: 1),
              ListTile(
                leading: discoveringIp
                    ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.wifi_find, color: Color(0xFF38BDF8)),
                title: const Text('Auto-Discover Server IP', style: TextStyle(fontWeight: FontWeight.w600)),
                subtitle: Text(
                  discoveringIp ? 'Scanning hotspot / LAN...' : 'Find laptop automatically when hotspot IP changes',
                  style: TextStyle(fontSize: 12, color: mutedFg),
                ),
                onTap: discoveringIp ? null : onAutoDiscover,
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        Text('ABOUT', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: mutedFg, letterSpacing: 1.1)),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(color: mutedBg, borderRadius: BorderRadius.circular(18)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('Node Cloud', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
              const SizedBox(height: 4),
              Text(
                'Personal offline-first media, gallery, files, and music server client.',
                style: TextStyle(fontSize: 13, color: mutedFg),
              ),
              const SizedBox(height: 10),
              Text('Version 1.0.0 • $drivesCount drive(s) configured', style: TextStyle(fontSize: 12, color: mutedFg)),
            ],
          ),
        ),
      ],
    );
  }
}
