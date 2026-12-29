import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import '../core/app_theme.dart';
import '../services/api_client.dart';
import '../widgets/auth_network_image.dart';

class PhotoMapScreen extends StatefulWidget {
  final CloudApiClient api;
  final double? initialLat;
  final double? initialLon;

  const PhotoMapScreen({
    super.key,
    required this.api,
    this.initialLat,
    this.initialLon,
  });

  @override
  State<PhotoMapScreen> createState() => _PhotoMapScreenState();
}

class _PhotoMapScreenState extends State<PhotoMapScreen> {
  bool _loading = true;
  bool _offlineListMode = false;
  List<Map<String, dynamic>> _items = [];
  List<Map<String, dynamic>>? _selectedCluster;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final raw = await widget.api.getPhotosMap();
      if (mounted) {
        setState(() {
          _items = raw.map((e) => Map<String, dynamic>.from(e as Map)).toList();
          _loading = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  List<_GeoCluster> _buildClusters() {
    final map = <String, List<Map<String, dynamic>>>{};
    for (final it in _items) {
      final lat = (it['lat'] as num).toDouble();
      final lon = (it['lon'] as num).toDouble();
      final key = '${(lat * 20).round() / 20},${(lon * 20).round() / 20}';
      map.putIfAbsent(key, () => []).add(it);
    }
    return map.entries.map((e) {
      final first = e.value.first;
      return _GeoCluster(
        center: LatLng((first['lat'] as num).toDouble(), (first['lon'] as num).toDouble()),
        items: e.value,
      );
    }).toList();
  }

  void _openFullImage(Map<String, dynamic> item) {
    final pid = item['id'] as int;
    Navigator.of(context).push(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => Scaffold(
          backgroundColor: Colors.black,
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            foregroundColor: Colors.white,
            title: Text(item['filename'] as String? ?? 'Photo', style: const TextStyle(fontSize: 14)),
          ),
          body: InteractiveViewer(
            child: Center(
              child: AuthNetworkImage(
                url: widget.api.photoFullUrl(pid),
                api: widget.api,
                fit: BoxFit.contain,
                placeholder: (_, _) => const CircularProgressIndicator(),
                errorWidget: (_, _, _) => const Icon(Icons.broken_image, color: Colors.white54, size: 48),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final clusters = _buildClusters();
    final center = (widget.initialLat != null && widget.initialLon != null)
        ? LatLng(widget.initialLat!, widget.initialLon!)
        : (clusters.isNotEmpty ? clusters.first.center : const LatLng(20.5937, 78.9629));

    return Scaffold(
      appBar: AppBar(
        title: Text('Photo Map (${_items.length})'),
        actions: [
          IconButton(
            tooltip: _offlineListMode ? 'Show Map' : 'Offline Location List',
            icon: Icon(_offlineListMode ? Icons.map_outlined : Icons.list_alt_outlined),
            onPressed: () => setState(() => _offlineListMode = !_offlineListMode),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _items.isEmpty
              ? const Center(child: Text('No geotagged photos found'))
              : _offlineListMode
                  ? ListView.builder(
                      padding: const EdgeInsets.all(14),
                      itemCount: clusters.length,
                      itemBuilder: (_, idx) {
                        final c = clusters[idx];
                        return Card(
                          margin: const EdgeInsets.only(bottom: 12),
                          child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '${c.center.latitude.toStringAsFixed(3)}, ${c.center.longitude.toStringAsFixed(3)} • ${c.items.length} photo(s)',
                                  style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
                                ),
                                const SizedBox(height: 8),
                                SizedBox(
                                  height: 84,
                                  child: ListView.separated(
                                    scrollDirection: Axis.horizontal,
                                    itemCount: c.items.length,
                                    separatorBuilder: (_, _) => const SizedBox(width: 8),
                                    itemBuilder: (_, i) {
                                      final it = c.items[i];
                                      return GestureDetector(
                                        onTap: () => _openFullImage(it),
                                        child: ClipRRect(
                                          borderRadius: BorderRadius.circular(10),
                                          child: AuthNetworkImage(
                                            url: widget.api.photoThumbUrl(it['id'] as int),
                                            api: widget.api,
                                            width: 84,
                                            height: 84,
                                            fit: BoxFit.cover,
                                          ),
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
                    )
                  : Stack(
                      children: [
                        FlutterMap(
                          options: MapOptions(
                            initialCenter: center,
                            initialZoom: widget.initialLat != null ? 13.0 : 4.5,
                            onTap: (_, _) => setState(() => _selectedCluster = null),
                          ),
                          children: [
                            TileLayer(
                              urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                              userAgentPackageName: 'com.localcloud.local_cloud_app',
                            ),
                            MarkerLayer(
                              markers: clusters.map((c) {
                                return Marker(
                                  point: c.center,
                                  width: 52,
                                  height: 52,
                                  child: GestureDetector(
                                    onTap: () => setState(() => _selectedCluster = c.items),
                                    child: Container(
                                      decoration: BoxDecoration(
                                        borderRadius: BorderRadius.circular(12),
                                        border: Border.all(color: AppColors.accent, width: 2),
                                        boxShadow: const [BoxShadow(color: Colors.black54, blurRadius: 6)],
                                      ),
                                      child: Stack(
                                        fit: StackFit.expand,
                                        children: [
                                          ClipRRect(
                                            borderRadius: BorderRadius.circular(10),
                                            child: AuthNetworkImage(
                                              url: widget.api.photoThumbUrl(c.items.first['id'] as int),
                                              api: widget.api,
                                              fit: BoxFit.cover,
                                            ),
                                          ),
                                          if (c.items.length > 1)
                                            Positioned(
                                              right: 2,
                                              bottom: 2,
                                              child: Container(
                                                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                                decoration: BoxDecoration(
                                                  color: Colors.black87,
                                                  borderRadius: BorderRadius.circular(999),
                                                ),
                                                child: Text(
                                                  '${c.items.length}',
                                                  style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.w700),
                                                ),
                                              ),
                                            ),
                                        ],
                                      ),
                                    ),
                                  ),
                                );
                              }).toList(),
                            ),
                          ],
                        ),
                        if (_selectedCluster != null)
                          Positioned(
                            left: 12,
                            right: 12,
                            bottom: 14,
                            child: Container(
                              height: 112,
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: const Color(0xEE121216),
                                borderRadius: BorderRadius.circular(18),
                                border: Border.all(color: Colors.white12),
                              ),
                              child: ListView.separated(
                                scrollDirection: Axis.horizontal,
                                itemCount: _selectedCluster!.length,
                                separatorBuilder: (_, _) => const SizedBox(width: 8),
                                itemBuilder: (_, idx) {
                                  final it = _selectedCluster![idx];
                                  return GestureDetector(
                                    onTap: () => _openFullImage(it),
                                    child: ClipRRect(
                                      borderRadius: BorderRadius.circular(12),
                                      child: AuthNetworkImage(
                                        url: widget.api.photoThumbUrl(it['id'] as int),
                                        api: widget.api,
                                        width: 92,
                                        height: 92,
                                        fit: BoxFit.cover,
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ),
                          ),
                      ],
                    ),
    );
  }
}

class _GeoCluster {
  final LatLng center;
  final List<Map<String, dynamic>> items;
  _GeoCluster({required this.center, required this.items});
}
