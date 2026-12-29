import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/api_client.dart';

class SubtitleCustomizationSheet extends StatefulWidget {
  final List<Map<String, dynamic>> tracks;
  final String? selectedTrackId;
  final double delaySeconds;
  final String sizePreset; // small | medium | large | xlarge
  final double bottomMargin;
  final ValueChanged<String?> onSelectTrack;
  final ValueChanged<double> onChangeDelay;
  final ValueChanged<String> onChangeSizePreset;
  final ValueChanged<double> onChangeBottomMargin;

  const SubtitleCustomizationSheet({
    super.key,
    required this.tracks,
    required this.selectedTrackId,
    required this.delaySeconds,
    required this.sizePreset,
    required this.bottomMargin,
    required this.onSelectTrack,
    required this.onChangeDelay,
    required this.onChangeSizePreset,
    required this.onChangeBottomMargin,
  });

  @override
  State<SubtitleCustomizationSheet> createState() => _SubtitleCustomizationSheetState();
}

class _SubtitleCustomizationSheetState extends State<SubtitleCustomizationSheet> {
  late String? _trackId = widget.selectedTrackId;
  late double _delay = widget.delaySeconds;
  late String _size = widget.sizePreset;
  late double _margin = widget.bottomMargin;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.subtitles, color: Color(0xFFE50914)),
                  const SizedBox(width: 10),
                  const Text('Subtitles & Timing', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700)),
                  const Spacer(),
                  IconButton(icon: const Icon(Icons.close, color: Colors.white60), onPressed: () => Navigator.pop(context)),
                ],
              ),
              const SizedBox(height: 8),
              const Text('Track', style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w600)),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  ChoiceChip(
                    label: const Text('Off'),
                    selected: _trackId == null,
                    onSelected: (_) {
                      setState(() => _trackId = null);
                      widget.onSelectTrack(null);
                    },
                  ),
                  ...widget.tracks.map((tr) {
                    final id = tr['id'] as String;
                    final label = '${tr['language'] ?? 'Default'} (${tr['source'] == 'embedded' ? 'Emb' : 'File'})';
                    return ChoiceChip(
                      label: Text(label, style: const TextStyle(fontSize: 12)),
                      selected: _trackId == id,
                      onSelected: (_) {
                        setState(() => _trackId = id);
                        widget.onSelectTrack(id);
                      },
                    );
                  }),
                ],
              ),
              const SizedBox(height: 14),
              const Text('Timing Offset', style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w600)),
              Row(
                children: [
                  TextButton(
                    onPressed: () {
                      setState(() => _delay = (_delay - 0.5).clamp(-15.0, 15.0));
                      widget.onChangeDelay(_delay);
                    },
                    child: const Text('-0.5s'),
                  ),
                  TextButton(
                    onPressed: _delay == 0
                        ? null
                        : () {
                            setState(() => _delay = 0.0);
                            widget.onChangeDelay(0.0);
                          },
                    child: Text('Reset (${_delay >= 0 ? '+' : ''}${_delay.toStringAsFixed(1)}s)'),
                  ),
                  TextButton(
                    onPressed: () {
                      setState(() => _delay = (_delay + 0.5).clamp(-15.0, 15.0));
                      widget.onChangeDelay(_delay);
                    },
                    child: const Text('+0.5s'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              const Text('Font Size', style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w600)),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                children: const [
                  ('small', 'Small'),
                  ('medium', 'Medium'),
                  ('large', 'Large'),
                  ('xlarge', 'Extra Large'),
                ].map((p) {
                  return ChoiceChip(
                    label: Text(p.$2, style: const TextStyle(fontSize: 12)),
                    selected: _size == p.$1,
                    onSelected: (_) {
                      setState(() => _size = p.$1);
                      widget.onChangeSizePreset(p.$1);
                    },
                  );
                }).toList(),
              ),
              const SizedBox(height: 12),
              Text('Bottom Margin: ${_margin.round()}px', style: const TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w600)),
              Slider(
                value: _margin.clamp(8.0, 100.0),
                min: 8.0,
                max: 100.0,
                onChanged: (v) {
                  setState(() => _margin = v);
                  widget.onChangeBottomMargin(v);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class CastToTvSheet extends StatefulWidget {
  final CloudApiClient api;
  final int videoId;
  final String title;
  final MethodChannel videoChannel;

  const CastToTvSheet({
    super.key,
    required this.api,
    required this.videoId,
    required this.title,
    required this.videoChannel,
  });

  @override
  State<CastToTvSheet> createState() => _CastToTvSheetState();
}

class _CastToTvSheetState extends State<CastToTvSheet> {
  bool _scanning = true;
  List<Map<String, dynamic>> _devices = [];
  String? _activeControlUrl;
  String? _signedUrl;
  String? _statusMsg;

  @override
  void initState() {
    super.initState();
    _discover();
  }

  Future<void> _discover() async {
    setState(() => _scanning = true);
    try {
      final devs = await widget.api.getCastDevices();
      if (mounted) {
        setState(() {
          _devices = devs.map((e) => Map<String, dynamic>.from(e as Map)).toList();
          _scanning = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _scanning = false);
    }
  }

  Future<void> _loadCastLink() async {
    try {
      final res = await widget.api.getVideoCastLink(widget.videoId);
      if (mounted) {
        setState(() => _signedUrl = res['signed_url'] as String?);
      }
    } catch (e) {
      if (mounted) setState(() => _statusMsg = 'Link error: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.cast_rounded, color: Color(0xFF38BDF8)),
                  const SizedBox(width: 10),
                  const Text('Cast to TV / External App', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700)),
                  const Spacer(),
                  IconButton(icon: const Icon(Icons.refresh, color: Colors.white70), onPressed: _discover),
                ],
              ),
              if (_statusMsg != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(_statusMsg!, style: const TextStyle(color: Color(0xFF38BDF8), fontSize: 12)),
                ),
              const SizedBox(height: 6),
              const Text('LAN DLNA / Smart TVs', style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w600)),
              const SizedBox(height: 6),
              if (_scanning)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 14),
                  child: Center(child: CircularProgressIndicator()),
                )
              else if (_devices.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 10),
                  child: Text('No DLNA Smart TVs found on LAN.', style: TextStyle(color: Colors.white54, fontSize: 12)),
                )
              else
                ..._devices.map((d) {
                  final ctrlUrl = d['control_url'] as String;
                  final active = _activeControlUrl == ctrlUrl;
                  return ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.tv, color: active ? const Color(0xFF38BDF8) : Colors.white70),
                    title: Text(d['name'] as String? ?? 'DLNA TV', style: const TextStyle(color: Colors.white)),
                    trailing: FilledButton(
                      onPressed: () async {
                        try {
                          await widget.api.castPlay(widget.videoId, ctrlUrl, title: widget.title);
                          if (mounted) {
                            setState(() {
                              _activeControlUrl = ctrlUrl;
                              _statusMsg = 'Casting to ${d['name']}';
                            });
                          }
                        } catch (e) {
                          if (mounted) setState(() => _statusMsg = '$e');
                        }
                      },
                      child: Text(active ? 'Casting' : 'Cast'),
                    ),
                  );
                }),
              if (_activeControlUrl != null) ...[
                const SizedBox(height: 8),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    IconButton(
                      tooltip: 'Play',
                      icon: const Icon(Icons.play_arrow, color: Colors.white),
                      onPressed: () => widget.api.castControl(_activeControlUrl!, 'play'),
                    ),
                    IconButton(
                      tooltip: 'Pause',
                      icon: const Icon(Icons.pause, color: Colors.white),
                      onPressed: () => widget.api.castControl(_activeControlUrl!, 'pause'),
                    ),
                    IconButton(
                      tooltip: 'Stop',
                      icon: const Icon(Icons.stop, color: Colors.redAccent),
                      onPressed: () => widget.api.castControl(_activeControlUrl!, 'stop'),
                    ),
                  ],
                ),
              ],
              const Divider(color: Colors.white12),
              if (!kIsWeb)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.open_in_new, color: Colors.white70),
                  title: const Text('Open in External Player / Cast App', style: TextStyle(color: Colors.white, fontSize: 14)),
                  onTap: () async {
                    await _loadCastLink();
                    if (_signedUrl != null) {
                      await widget.videoChannel.invokeMethod('openExternalVideo', {'url': _signedUrl});
                    }
                  },
                ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.qr_code_2, color: Colors.white70),
                title: const Text('Show LAN TV Signed Link (4h)', style: TextStyle(color: Colors.white, fontSize: 14)),
                onTap: _loadCastLink,
              ),
              if (_signedUrl != null)
                Container(
                  margin: const EdgeInsets.only(top: 6),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(color: Colors.white10, borderRadius: BorderRadius.circular(10)),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          _signedUrl!,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: Colors.white70, fontSize: 11),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Copy Link',
                        icon: const Icon(Icons.copy, size: 18, color: Color(0xFF38BDF8)),
                        onPressed: () {
                          Clipboard.setData(ClipboardData(text: _signedUrl!));
                          setState(() => _statusMsg = 'Signed 4-hour LAN link copied');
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
}

class SeekSpritePreview extends StatelessWidget {
  final ui.Image? spriteImage;
  final Map<String, dynamic>? spriteMeta;
  final double positionSec;
  final String timestampText;

  const SeekSpritePreview({
    super.key,
    required this.spriteImage,
    required this.spriteMeta,
    required this.positionSec,
    required this.timestampText,
  });

  @override
  Widget build(BuildContext context) {
    final hasSprite = spriteImage != null && spriteMeta != null && spriteMeta!['status'] == 'ready';
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: Colors.black87,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.white24),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (hasSprite)
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: SizedBox(
                width: 160,
                height: 90,
                child: CustomPaint(
                  painter: _SpriteFramePainter(
                    image: spriteImage!,
                    meta: spriteMeta!,
                    positionSec: positionSec,
                  ),
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            child: Text(
              timestampText,
              style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
  }
}

class _SpriteFramePainter extends CustomPainter {
  final ui.Image image;
  final Map<String, dynamic> meta;
  final double positionSec;

  _SpriteFramePainter({
    required this.image,
    required this.meta,
    required this.positionSec,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final interval = ((meta['interval_sec'] as num?) ?? 10).toDouble().clamp(1.0, 600.0);
    final tw = ((meta['tile_width'] as num?) ?? 160).toDouble();
    final th = ((meta['tile_height'] as num?) ?? 90).toDouble();
    final cols = ((meta['cols'] as num?) ?? 10).toInt().clamp(1, 100);
    final count = ((meta['count'] as num?) ?? 1).toInt().clamp(1, 1000);

    final idx = (positionSec / interval).floor().clamp(0, count - 1);
    final col = idx % cols;
    final row = idx ~/ cols;
    final src = Rect.fromLTWH(col * tw, row * th, tw, th);
    final dst = Rect.fromLTWH(0, 0, size.width, size.height);
    canvas.drawImageRect(image, src, dst, Paint()..filterQuality = FilterQuality.low);
  }

  @override
  bool shouldRepaint(covariant _SpriteFramePainter oldDelegate) =>
      oldDelegate.positionSec != positionSec || oldDelegate.image != image;
}
