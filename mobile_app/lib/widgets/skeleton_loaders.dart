import 'package:flutter/material.dart';

class SkeletonBox extends StatefulWidget {
  final double? width;
  final double height;
  final double radius;

  const SkeletonBox({
    super.key,
    this.width,
    required this.height,
    this.radius = 12,
  });

  @override
  State<SkeletonBox> createState() => _SkeletonBoxState();
}

class _SkeletonBoxState extends State<SkeletonBox> with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (_, _) {
        final alpha = 0.05 + (_ctrl.value * 0.07);
        return Container(
          width: widget.width,
          height: widget.height,
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: alpha),
            borderRadius: BorderRadius.circular(widget.radius),
          ),
        );
      },
    );
  }
}

class HomeDashboardSkeleton extends StatelessWidget {
  const HomeDashboardSkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(18, 10, 18, 24),
      children: [
        const SkeletonBox(width: 140, height: 18, radius: 8),
        const SizedBox(height: 10),
        const SkeletonBox(width: 220, height: 42, radius: 10),
        const SizedBox(height: 12),
        const SkeletonBox(height: 86, radius: 18),
        const SizedBox(height: 16),
        SizedBox(
          height: 175,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: 2,
            separatorBuilder: (_, _) => const SizedBox(width: 12),
            itemBuilder: (_, _) => const SkeletonBox(width: 280, height: 175, radius: 18),
          ),
        ),
        const SizedBox(height: 16),
        Row(
          children: const [
            Expanded(child: SkeletonBox(height: 76, radius: 16)),
            SizedBox(width: 10),
            Expanded(child: SkeletonBox(height: 76, radius: 16)),
          ],
        ),
      ],
    );
  }
}

class PhotoGridSkeleton extends StatelessWidget {
  const PhotoGridSkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    final cols = MediaQuery.sizeOf(context).width >= 1050
        ? 7
        : (MediaQuery.sizeOf(context).width >= 720 ? 5 : 3);
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(18, 10, 18, 24),
      itemCount: cols * 5,
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: cols,
        mainAxisSpacing: 4,
        crossAxisSpacing: 4,
      ),
      itemBuilder: (_, _) => const SkeletonBox(height: 100, radius: 10),
    );
  }
}

class VideoShelvesSkeleton extends StatelessWidget {
  const VideoShelvesSkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const SkeletonBox(height: 210, radius: 16),
        const SizedBox(height: 20),
        const SkeletonBox(width: 140, height: 18, radius: 8),
        const SizedBox(height: 10),
        SizedBox(
          height: 110,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: 3,
            separatorBuilder: (_, _) => const SizedBox(width: 10),
            itemBuilder: (_, _) => const SkeletonBox(width: 170, height: 100, radius: 10),
          ),
        ),
      ],
    );
  }
}

class MusicLibrarySkeleton extends StatelessWidget {
  const MusicLibrarySkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(18, 10, 18, 24),
      itemCount: 8,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (_, _) => Row(
        children: const [
          SkeletonBox(width: 48, height: 48, radius: 8),
          SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SkeletonBox(width: 180, height: 14, radius: 6),
                SizedBox(height: 6),
                SkeletonBox(width: 120, height: 11, radius: 6),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
