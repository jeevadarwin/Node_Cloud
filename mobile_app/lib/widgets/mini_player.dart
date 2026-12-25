import 'dart:async';
import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import '../services/api_client.dart';
import '../services/audio_controller.dart';

class MiniPlayerBar extends StatelessWidget {
  final AudioController audio;
  final CloudApiClient api;
  final Color mutedBg;
  final Color mutedFg;
  final VoidCallback onTap;

  const MiniPlayerBar({
    super.key,
    required this.audio,
    required this.api,
    required this.mutedBg,
    required this.mutedFg,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final track = audio.currentTrack!;
    final tid = (track['id'] as int?) ?? 0;
    final durMs = audio.duration.inMilliseconds > 0 ? audio.duration.inMilliseconds.toDouble() : 1.0;
    final posMs = audio.position.inMilliseconds.toDouble().clamp(0.0, durMs);

    return GestureDetector(
      onTap: onTap,
      child: Container(
        margin: const EdgeInsets.fromLTRB(10, 0, 10, 8),
        padding: const EdgeInsets.fromLTRB(12, 8, 8, 4),
        decoration: BoxDecoration(
          color: const Color(0xFF18181B),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: Colors.white12),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                if (tid > 0)
                  ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: Image.network(
                      api.musicCoverUrl(tid),
                      width: 44,
                      height: 44,
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) => Container(
                        width: 44,
                        height: 44,
                        color: mutedBg,
                        child: const Icon(Icons.music_note, color: Colors.white38),
                      ),
                    ),
                  ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        track['title'] as String? ?? '',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600, fontSize: 13),
                      ),
                      Text(
                        audio.lastError != null ? 'Playback error' : (track['artist'] as String? ?? ''),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: audio.lastError != null ? Colors.redAccent : mutedFg,
                        ),
                      ),
                    ],
                  ),
                ),
                audio.isLoading
                    ? const Padding(
                        padding: EdgeInsets.all(10),
                        child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)),
                      )
                    : IconButton(
                        icon: Icon(audio.isPlaying ? Icons.pause : Icons.play_arrow, color: Colors.white, size: 26),
                        onPressed: audio.togglePlay,
                      ),
                IconButton(icon: const Icon(Icons.skip_next, color: Colors.white, size: 26), onPressed: audio.next),
              ],
            ),
            const SizedBox(height: 4),
            LinearProgressIndicator(
              value: posMs / durMs,
              minHeight: 2,
              backgroundColor: Colors.white12,
              valueColor: const AlwaysStoppedAnimation(Colors.white),
            ),
          ],
        ),
      ),
    );
  }
}

class NowPlayingSheet extends StatefulWidget {
  final AudioController audio;
  final CloudApiClient api;

  const NowPlayingSheet({super.key, required this.audio, required this.api});

  @override
  State<NowPlayingSheet> createState() => _NowPlayingSheetState();
}

class _NowPlayingSheetState extends State<NowPlayingSheet> {
  String? _subTab; // null | queue | lyrics | stats
  Map<String, dynamic>? _trackStats;
  bool _videoMode = false;
  Player? _inlinePlayer;
  VideoController? _inlineVideoCtrl;
  final ScrollController _lyricsScrollCtrl = ScrollController();
  int _lastScrolledLyric = -1;
  final Map<int, GlobalKey> _lyricKeys = {};
  StreamSubscription<Duration>? _inlinePosSub;

  @override
  void initState() {
    super.initState();
    widget.audio.addListener(_refresh);
  }

  void _refresh() {
    if (!mounted) return;
    setState(() {});
    final idx = widget.audio.activeLyricIndex;
    if (_subTab == 'lyrics' && idx >= 0 && idx != _lastScrolledLyric) {
      _lastScrolledLyric = idx;
      final ctx = _lyricKeys[idx]?.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(
          ctx,
          alignment: 0.45,
          duration: const Duration(milliseconds: 280),
          curve: Curves.easeOutCubic,
        );
      }
    }
  }

  Future<void> _toggleInlineVideo(Map<String, dynamic> track) async {
    if (_videoMode) {
      final vPos = _inlinePlayer?.state.position ?? widget.audio.position;
      await _inlinePosSub?.cancel();
      _inlinePosSub = null;
      await _inlinePlayer?.dispose();
      _inlinePlayer = null;
      _inlineVideoCtrl = null;
      setState(() => _videoMode = false);
      await widget.audio.seek(vPos);
      widget.audio.player.play();
    } else {
      final pos = widget.audio.position;
      widget.audio.player.pause();
      final p = Player();
      final vc = VideoController(p);
      setState(() {
        _inlinePlayer = p;
        _inlineVideoCtrl = vc;
        _videoMode = true;
      });
      _inlinePosSub = p.stream.position.listen((vPos) {
        widget.audio.position = vPos;
        widget.audio.updateLyricForPosition(vPos);
        if (mounted) _refresh();
      });
      final url = widget.api.streamUrl(track['drive'] as String, track['rel_path'] as String);
      await p.open(Media(url));
      if (pos.inMilliseconds > 0) {
        await p.stream.duration.firstWhere((d) => d.inMilliseconds > 0);
        await p.seek(pos);
      }
    }
  }

  @override
  void dispose() {
    _inlinePosSub?.cancel();
    _lyricsScrollCtrl.dispose();
    _inlinePlayer?.dispose();
    widget.audio.removeListener(_refresh);
    super.dispose();
  }

  String _fmtDur(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final track = widget.audio.currentTrack;
    if (track == null) return const SizedBox.shrink();
    final tid = (track['id'] as int?) ?? 0;
    final maxSec = widget.audio.duration.inSeconds > 0 ? widget.audio.duration.inSeconds.toDouble() : 1.0;
    final curSec = widget.audio.position.inSeconds.toDouble().clamp(0.0, maxSec);

    return SafeArea(
      child: Container(
        height: MediaQuery.of(context).size.height * 0.94,
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
        child: Column(
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                IconButton(icon: const Icon(Icons.keyboard_arrow_down, color: Colors.white), onPressed: () => Navigator.pop(context)),
                const Text('NOW PLAYING', style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w600)),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if ((track['rel_path'] as String? ?? '').toLowerCase().endsWith('.mp4') ||
                        (track['rel_path'] as String? ?? '').toLowerCase().endsWith('.m4v') ||
                        (track['rel_path'] as String? ?? '').toLowerCase().endsWith('.webm'))
                      IconButton(
                        tooltip: _videoMode ? 'Switch to Audio' : 'Watch Video',
                        icon: Icon(
                          _videoMode ? Icons.music_note : Icons.ondemand_video,
                          color: _videoMode ? const Color(0xFF38BDF8) : Colors.white,
                        ),
                        onPressed: () => _toggleInlineVideo(track),
                      ),
                    TextButton(
                      onPressed: widget.audio.cycleSpeed,
                      child: Text('${widget.audio.speed}x', style: const TextStyle(color: Colors.white)),
                    ),
                  ],
                ),
              ],
            ),
            Expanded(
              child: _subTab == null
                  ? Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        if (_videoMode && _inlineVideoCtrl != null)
                          ClipRRect(
                            borderRadius: BorderRadius.circular(18),
                            child: AspectRatio(
                              aspectRatio: 16 / 9,
                              child: Video(controller: _inlineVideoCtrl!),
                            ),
                          )
                        else if (tid > 0)
                          ClipRRect(
                            borderRadius: BorderRadius.circular(18),
                            child: Image.network(
                              widget.api.musicCoverUrl(tid),
                              width: 260,
                              height: 260,
                              fit: BoxFit.cover,
                              errorBuilder: (_, _, _) => Container(
                                width: 260,
                                height: 260,
                                color: const Color(0xFF18181B),
                                child: const Icon(Icons.music_note, size: 64, color: Colors.white38),
                              ),
                            ),
                          ),
                        const SizedBox(height: 22),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: Text(
                            track['title'] as String? ?? '',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w700),
                          ),
                        ),
                        const SizedBox(height: 4),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: Text(
                            '${track['artist']} • ${track['album']}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: Colors.white70, fontSize: 14),
                          ),
                        ),
                      ],
                    )
                  : _subTab == 'queue'
                      ? ListView.builder(
                          itemCount: widget.audio.queue.length,
                          itemBuilder: (_, idx) {
                            final q = widget.audio.queue[idx];
                            final isCur = idx == widget.audio.currentIndex;
                            return ListTile(
                              selected: isCur,
                              selectedTileColor: Colors.white12,
                              title: Text(q['title'] as String? ?? '', style: const TextStyle(color: Colors.white), maxLines: 1, overflow: TextOverflow.ellipsis),
                              subtitle: Text(q['artist'] as String? ?? '', style: const TextStyle(color: Colors.white60)),
                              onTap: () => widget.audio.playAtIndex(idx),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  IconButton(icon: const Icon(Icons.playlist_play, color: Colors.white70), onPressed: () => widget.audio.moveNextInQueue(idx)),
                                  IconButton(icon: const Icon(Icons.close, color: Colors.redAccent), onPressed: () => widget.audio.removeFromQueue(idx)),
                                ],
                              ),
                            );
                          },
                        )
                      : _subTab == 'lyrics'
                          ? widget.audio.lyrics.isEmpty
                              ? const Center(child: Text('No synced .lrc lyrics found', style: TextStyle(color: Colors.white54)))
                              : ListView.builder(
                                  controller: _lyricsScrollCtrl,
                                  itemCount: widget.audio.lyrics.length,
                                  itemBuilder: (_, idx) {
                                    final line = widget.audio.lyrics[idx];
                                    final active = idx == widget.audio.activeLyricIndex;
                                    final key = _lyricKeys.putIfAbsent(idx, () => GlobalKey());
                                    return InkWell(
                                      key: key,
                                      borderRadius: BorderRadius.circular(10),
                                      onTap: () => widget.audio.seek(Duration(milliseconds: ((line['time'] as num) * 1000).round())),
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
                                        child: AnimatedOpacity(
                                          opacity: active ? 1.0 : 0.42,
                                          duration: const Duration(milliseconds: 260),
                                          curve: Curves.easeOutCubic,
                                          child: AnimatedDefaultTextStyle(
                                            duration: const Duration(milliseconds: 260),
                                            curve: Curves.easeOutCubic,
                                            style: TextStyle(
                                              color: Colors.white,
                                              fontSize: active ? 19 : 15,
                                              fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                                            ),
                                            child: Text(line['text'] as String),
                                          ),
                                        ),
                                      ),
                                    );
                                  },
                                )
                          : Center(
                              child: Text(
                                'Plays: ${_trackStats?['plays'] ?? 0}\nSeconds listened: ${_trackStats?['seconds_listened'] ?? 0}s',
                                textAlign: TextAlign.center,
                                style: const TextStyle(color: Colors.white, fontSize: 16),
                              ),
                            ),
            ),
            Slider(
              value: curSec,
              max: maxSec,
              onChanged: (v) {
                final target = Duration(seconds: v.round());
                if (_videoMode && _inlinePlayer != null) {
                  _inlinePlayer!.seek(target);
                } else {
                  widget.audio.seek(target);
                }
              },
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(_fmtDur(widget.audio.position), style: const TextStyle(color: Colors.white70, fontSize: 11)),
                Text(_fmtDur(widget.audio.duration), style: const TextStyle(color: Colors.white70, fontSize: 11)),
              ],
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                IconButton(
                  icon: Icon(Icons.shuffle, color: widget.audio.shuffle ? const Color(0xFF38BDF8) : Colors.white70),
                  onPressed: widget.audio.toggleShuffle,
                ),
                IconButton(icon: const Icon(Icons.skip_previous, color: Colors.white, size: 26), onPressed: widget.audio.previous),
                IconButton(
                  icon: const Icon(Icons.replay_10, color: Colors.white70, size: 24),
                  onPressed: () {
                    if (_videoMode && _inlinePlayer != null) {
                      final next = (_inlinePlayer!.state.position.inSeconds - 10).clamp(0, _inlinePlayer!.state.duration.inSeconds);
                      _inlinePlayer!.seek(Duration(seconds: next));
                    } else {
                      widget.audio.seekBy(-10);
                    }
                  },
                ),
                IconButton(
                  icon: Icon(
                    (_videoMode && _inlinePlayer != null ? _inlinePlayer!.state.playing : widget.audio.isPlaying)
                        ? Icons.pause_circle_filled
                        : Icons.play_circle_filled,
                    color: Colors.white,
                    size: 56,
                  ),
                  onPressed: () {
                    if (_videoMode && _inlinePlayer != null) {
                      _inlinePlayer!.playOrPause();
                      setState(() {});
                    } else {
                      widget.audio.togglePlay();
                    }
                  },
                ),
                IconButton(
                  icon: const Icon(Icons.forward_10, color: Colors.white70, size: 24),
                  onPressed: () {
                    if (_videoMode && _inlinePlayer != null) {
                      final maxS = _inlinePlayer!.state.duration.inSeconds > 0 ? _inlinePlayer!.state.duration.inSeconds : 36000;
                      final next = (_inlinePlayer!.state.position.inSeconds + 10).clamp(0, maxS);
                      _inlinePlayer!.seek(Duration(seconds: next));
                    } else {
                      widget.audio.seekBy(10);
                    }
                  },
                ),
                IconButton(icon: const Icon(Icons.skip_next, color: Colors.white, size: 26), onPressed: widget.audio.next),
                TextButton(
                  onPressed: widget.audio.cycleRepeat,
                  child: Text(
                    widget.audio.repeatMode.name.toUpperCase(),
                    style: TextStyle(color: widget.audio.repeatMode != RepeatState.off ? const Color(0xFF38BDF8) : Colors.white70),
                  ),
                ),
              ],
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                _npTabBtn('UP NEXT', 'queue'),
                _npTabBtn('LYRICS', 'lyrics'),
                _npTabBtn('STATS', 'stats', onTapExtra: () async {
                  if (tid > 0) {
                    final st = await widget.api.getTrackStats(tid);
                    if (mounted) setState(() => _trackStats = st);
                  }
                }),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _npTabBtn(String label, String key, {VoidCallback? onTapExtra}) {
    final active = _subTab == key;
    return TextButton(
      onPressed: () {
        setState(() => _subTab = active ? null : key);
        if (!active && onTapExtra != null) onTapExtra();
      },
      child: Text(
        label,
        style: TextStyle(
          color: active ? Colors.white : Colors.white54,
          fontWeight: FontWeight.w700,
          fontSize: 12,
        ),
      ),
    );
  }
}
