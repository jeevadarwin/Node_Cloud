import 'package:flutter/material.dart';

class FamOption {
  final String label;
  final IconData icon;
  final VoidCallback onTap;
  final bool isDanger;

  FamOption({
    required this.label,
    required this.icon,
    required this.onTap,
    this.isDanger = false,
  });
}

class AppGridItem {
  final String label;
  final IconData icon;
  final Color color;
  final VoidCallback onTap;

  const AppGridItem({
    required this.label,
    required this.icon,
    required this.color,
    required this.onTap,
  });
}
