import 'dart:async';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../services/api_client.dart';
import '../services/audio_controller.dart';
import 'audio_effects_sheet.dart';
import 'auth_network_image.dart';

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
    final durMs = audio.duration.inMilliseconds > 0
        ? audio.duration.inMilliseconds.toDouble()
        : 1.0;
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
                  _StableTrackCover(
                    key: ValueKey('cover_$tid'),
                    api: api,
                    trackId: tid,
                    size: 44,
                    radius: 6,
                    iconSize: 20,
                    placeholderColor: mutedBg,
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
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w600,
                          fontSize: 13,
                        ),
                      ),
                      Text(
                        audio.lastError != null
                            ? 'Playback error'
                            : (track['artist'] as String? ?? ''),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: audio.lastError != null
                              ? Colors.redAccent
                              : mutedFg,
                        ),
                      ),
                    ],
                  ),
                ),
                audio.isLoading
                    ? const Padding(
                        padding: EdgeInsets.all(10),
                        child: SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        ),
                      )
                    : IconButton(
                        icon: Icon(
                          audio.isPlaying ? Icons.pause : Icons.play_arrow,
                          color: Colors.white,
                          size: 26,
                        ),
                        onPressed: audio.togglePlay,
                      ),
                IconButton(
                  icon: const Icon(
                    Icons.skip_next,
                    color: Colors.white,
                    size: 26,
                  ),
                  onPressed: audio.next,
                ),
                IconButton(
                  tooltip: 'Close player',
                  icon: const Icon(
                    Icons.close,
                    color: Colors.white70,
                    size: 22,
                  ),
                  onPressed: audio.stopAndClose,
                ),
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
  final Future<Player> Function()? debugInlinePlayerFactory;

  const NowPlayingSheet({
    super.key,
    required this.audio,
    required this.api,
    this.debugInlinePlayerFactory,
  });

  @override
  State<NowPlayingSheet> createState() => _NowPlayingSheetState();
}

class _NowPlayingSheetState extends State<NowPlayingSheet> {
  String? _subTab; // null | queue | lyrics | stats
  Map<String, dynamic>? _trackStats;
  bool _videoMode = false;
  int _videoSeq = 0;
  Future<void>? _teardownInFlight;
  String? _videoLoadedTrackKey;
  Player? _inlinePlayer;
  VideoController? _inlineVideoCtrl;
  final ScrollController _lyricsScrollCtrl = ScrollController();
  int _lastScrolledLyric = -1;
  final Map<int, GlobalKey> _lyricKeys = {};
  StreamSubscription<Duration>? _inlinePosSub;
  StreamSubscription<bool>? _inlineCompletedSub;
  bool _lastInlineCompleted = false;

  static String _trackKey(Map<String, dynamic>? track) {
    if (track == null) return '';
    return '${track['id']}|${track['drive']}|${track['rel_path']}';
  }

  @override
  void initState() {
    super.initState();
    widget.audio.addListener(_refresh);
  }

  void _refresh() {
    if (!mounted) return;
    final curKey = _trackKey(widget.audio.currentTrack);
    if ((_videoMode || _inlinePlayer != null) &&
        _videoLoadedTrackKey != null &&
        curKey != _videoLoadedTrackKey) {
      unawaited(_teardownInlineVideo(exitMode: true));
    }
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

  Future<void> _teardownInlineVideo({bool exitMode = true}) {
    ++_videoSeq;
    final existing = _teardownInFlight;
    if (existing != null) {
      return existing.then((_) async {
        if (exitMode && _videoMode && mounted) {
          setState(() => _videoMode = false);
        }
      });
    }
    final fut = _performTeardown(exitMode: exitMode).whenComplete(() {
      _teardownInFlight = null;
    });
    _teardownInFlight = fut;
    return fut;
  }

  Future<void> _performTeardown({required bool exitMode}) async {
    widget.audio.setExternalVideoStopper(null);
    final posSub = _inlinePosSub;
    final doneSub = _inlineCompletedSub;
    final p = _inlinePlayer;
    _inlinePosSub = null;
    _inlineCompletedSub = null;
    _inlinePlayer = null;
    _inlineVideoCtrl = null;
    _videoLoadedTrackKey = null;
    _lastInlineCompleted = false;
    if (exitMode && mounted) {
      setState(() => _videoMode = false);
    }
    await posSub?.cancel();
    await doneSub?.cancel();
    if (p != null) {
      try {
        await p.setVolume(0);
      } catch (_) {}
      try {
        await p.stop();
      } catch (_) {}
      try {
        await p.dispose();
      } catch (_) {}
    }
  }

  Future<void> _toggleInlineVideo(Map<String, dynamic> track) async {
    if (_videoMode || _inlinePlayer != null) {
      final vPos = _inlinePlayer?.state.position ?? widget.audio.position;
      await _teardownInlineVideo(exitMode: true);
      if (!mounted) return;
      await widget.audio.seek(vPos);
      await widget.audio.play();
      return;
    }

    if (_teardownInFlight != null) {
      await _teardownInFlight;
    }
    if (!mounted) return;

    final seq = ++_videoSeq;
    final targetKey = _trackKey(track);
    final pos = widget.audio.position;
    await widget.audio.pause();
    if (!mounted || seq != _videoSeq) return;

    final p = widget.debugInlinePlayerFactory != null
        ? await widget.debugInlinePlayerFactory!()
        : Player();
    if (!mounted || seq != _videoSeq) {
      try {
        await p.setVolume(0);
        await p.stop();
        await p.dispose();
      } catch (_) {}
      return;
    }
    final vc = widget.debugInlinePlayerFactory != null
        ? null
        : VideoController(p);

    _inlinePlayer = p;
    _inlineVideoCtrl = vc;
    _videoLoadedTrackKey = targetKey;
    _lastInlineCompleted = false;
    _videoMode = true;
    widget.audio.setExternalVideoStopper(
      () => _teardownInlineVideo(exitMode: true),
    );
    if (mounted) setState(() {});

    _inlinePosSub = p.stream.position.listen((vPos) {
      if (!mounted || seq != _videoSeq || _inlinePlayer != p) return;
      widget.audio.position = vPos;
      widget.audio.updateLyricForPosition(vPos);
      _refresh();
    });
    _inlineCompletedSub = p.stream.completed.listen((done) {
      final prev = _lastInlineCompleted;
      _lastInlineCompleted = done;
      if (!mounted || seq != _videoSeq || _inlinePlayer != p) return;
      if (done && !prev) {
        unawaited(
          _teardownInlineVideo(exitMode: true).then((_) {
            if (mounted) return widget.audio.next();
          }),
        );
      }
    });

    final url = await widget.api.resolvePlayableStreamUrl(
      widget.api.streamUrl(
        track['drive'] as String,
        track['rel_path'] as String,
      ),
    );
    if (!mounted || seq != _videoSeq) {
      await _teardownInlineVideo(exitMode: true);
      return;
    }
    await p.open(
      Media(
        url,
        httpHeaders: url.startsWith('http://127.0.0.1:')
            ? const {}
            : widget.api.authHeaders,
      ),
    );
    if (!mounted || seq != _videoSeq) {
      await _teardownInlineVideo(exitMode: true);
      return;
    }
    if (pos.inMilliseconds > 0) {
      try {
        final d = await p.stream.duration
            .firstWhere((dur) => dur.inMilliseconds > 0)
            .timeout(
              const Duration(seconds: 5),
              onTimeout: () => Duration.zero,
            );
        if (!mounted || seq != _videoSeq) {
          await _teardownInlineVideo(exitMode: true);
          return;
        }
        if (d > Duration.zero) {
          await p.seek(pos);
        }
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    ++_videoSeq;
    widget.audio.setExternalVideoStopper(null);
    unawaited(_inlinePosSub?.cancel());
    unawaited(_inlineCompletedSub?.cancel());
    final p = _inlinePlayer;
    _inlinePlayer = null;
    _inlineVideoCtrl = null;
    if (p != null) {
      unawaited(() async {
        try {
          await p.setVolume(0);
          await p.stop();
          await p.dispose();
        } catch (_) {}
      }());
    }
    _lyricsScrollCtrl.dispose();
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
    final maxSec = widget.audio.duration.inSeconds > 0
        ? widget.audio.duration.inSeconds.toDouble()
        : 1.0;
    final curSec = widget.audio.position.inSeconds.toDouble().clamp(
      0.0,
      maxSec,
    );

    return SafeArea(
      child: Container(
        height: MediaQuery.of(context).size.height * 0.94,
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
        child: Column(
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                IconButton(
                  icon: const Icon(
                    Icons.keyboard_arrow_down,
                    color: Colors.white,
                  ),
                  onPressed: () => Navigator.pop(context),
                ),
                const Expanded(
                  child: Text(
                    'NOW PLAYING',
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: Colors.white70,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Flexible(
                  fit: FlexFit.loose,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerRight,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                  children: [
                    if ((track['rel_path'] as String? ?? '')
                            .toLowerCase()
                            .endsWith('.mp4') ||
                        (track['rel_path'] as String? ?? '')
                            .toLowerCase()
                            .endsWith('.m4v') ||
                        (track['rel_path'] as String? ?? '')
                            .toLowerCase()
                            .endsWith('.webm'))
                      IconButton(
                        tooltip: _videoMode ? 'Switch to Audio' : 'Watch Video',
                        icon: Icon(
                          _videoMode ? Icons.music_note : Icons.ondemand_video,
                          color: _videoMode
                              ? const Color(0xFF38BDF8)
                              : Colors.white,
                        ),
                        onPressed: () => _toggleInlineVideo(track),
                      ),
                    IconButton(
                      tooltip: (track['is_favorite'] == true)
                          ? 'Remove from Favorites'
                          : 'Favorite',
                      icon: Icon(
                        (track['is_favorite'] == true)
                            ? Icons.favorite
                            : Icons.favorite_border,
                        color: (track['is_favorite'] == true)
                            ? Colors.pinkAccent
                            : Colors.white70,
                        size: 20,
                      ),
                      onPressed: tid <= 0
                          ? null
                          : () async {
                              try {
                                final fav = await widget.api
                                    .toggleTrackFavorite(tid);
                                track['is_favorite'] = fav;
                                if (mounted) _refresh();
                              } catch (_) {}
                            },
                    ),
                    IconButton(
                      tooltip: 'Audio Effects & EQ',
                      icon: Icon(
                        Icons.equalizer,
                        color:
                            (widget.audio.eqEnabled ||
                                widget.audio.crossfadeSeconds > 0 ||
                                widget.audio.volumeNormalization)
                            ? const Color(0xFF38BDF8)
                            : Colors.white70,
                        size: 20,
                      ),
                      onPressed: () =>
                          showAudioEffectsSheet(context, widget.audio),
                    ),
                    IconButton(
                      tooltip: 'Sleep Timer',
                      icon: Icon(
                        Icons.bedtime_outlined,
                        color: widget.audio.hasSleepTimer
                            ? const Color(0xFF38BDF8)
                            : Colors.white70,
                        size: 20,
                      ),
                      onPressed: () => _showSleepTimerSheet(context),
                    ),
                    if (widget.audio.hasSleepTimer)
                      Padding(
                        padding: const EdgeInsets.only(right: 4),
                        child: Text(
                          widget.audio.sleepTimerLabel,
                          style: const TextStyle(
                            color: Color(0xFF38BDF8),
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    TextButton(
                      onPressed: widget.audio.cycleSpeed,
                      child: Text(
                        '${widget.audio.speed}x',
                        style: const TextStyle(color: Colors.white),
                      ),
                    ),
                    IconButton(
                      tooltip: 'Close player',
                      icon: const Icon(Icons.close, color: Colors.white70),
                      onPressed: () {
                        unawaited(widget.audio.stopAndClose());
                        Navigator.of(context).pop();
                      },
                    ),
                  ],
                ),
                  ),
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
                          _StableTrackCover(
                            key: ValueKey('cover_$tid'),
                            api: widget.api,
                            trackId: tid,
                            size: 260,
                            radius: 18,
                            iconSize: 64,
                            placeholderColor: const Color(0xFF18181B),
                          ),
                        const SizedBox(height: 22),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: Text(
                            track['title'] as String? ?? '',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 20,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        const SizedBox(height: 4),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: Text(
                            '${track['artist']} • ${track['album']}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 14,
                            ),
                          ),
                        ),
                      ],
                    )
                  : _subTab == 'queue'
                  ? ReorderableListView.builder(
                      itemCount: widget.audio.queue.length,
                      onReorderItem: (oldIdx, newIdx) =>
                          widget.audio.reorderQueue(
                            oldIdx,
                            newIdx > oldIdx ? newIdx + 1 : newIdx,
                          ),
                      buildDefaultDragHandles: false,
                      itemBuilder: (_, idx) {
                        final q = widget.audio.queue[idx];
                        final isCur = idx == widget.audio.currentIndex;
                        return ListTile(
                          key: ValueKey(
                            'q_${idx}_${q['drive']}_${q['rel_path']}',
                          ),
                          selected: isCur,
                          selectedTileColor: Colors.white12,
                          leading: ReorderableDragStartListener(
                            index: idx,
                            child: const Icon(
                              Icons.drag_handle,
                              color: Colors.white54,
                            ),
                          ),
                          title: Text(
                            q['title'] as String? ?? '',
                            style: TextStyle(
                              color: isCur
                                  ? const Color(0xFF38BDF8)
                                  : Colors.white,
                              fontWeight: isCur
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            q['artist'] as String? ?? '',
                            style: const TextStyle(color: Colors.white60),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          onTap: () async {
                            if (_videoMode || _inlinePlayer != null) {
                              await _teardownInlineVideo(exitMode: true);
                            }
                            await widget.audio.playAtIndex(idx);
                          },
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (!isCur)
                                IconButton(
                                  tooltip: 'Play Next',
                                  icon: const Icon(
                                    Icons.playlist_play,
                                    color: Colors.white70,
                                  ),
                                  onPressed: () =>
                                      widget.audio.moveNextInQueue(idx),
                                ),
                              IconButton(
                                tooltip: 'Remove from Queue',
                                icon: const Icon(
                                  Icons.close,
                                  color: Colors.redAccent,
                                ),
                                onPressed: () async {
                                  if (isCur &&
                                      (_videoMode || _inlinePlayer != null)) {
                                    await _teardownInlineVideo(exitMode: true);
                                  }
                                  widget.audio.removeFromQueueAt(idx);
                                },
                              ),
                            ],
                          ),
                        );
                      },
                    )
                  : _subTab == 'lyrics'
                  ? widget.audio.lyrics.isEmpty
                        ? const Center(
                            child: Text(
                              'No lyrics found',
                              style: TextStyle(color: Colors.white54),
                            ),
                          )
                        : Column(
                            children: [
                              Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  TextButton(
                                    onPressed: () =>
                                        widget.audio.adjustLyricsOffset(-500),
                                    child: const Text(
                                      '-0.5s',
                                      style: TextStyle(
                                        color: Colors.white70,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ),
                                  TextButton(
                                    onPressed: widget.audio.lyricsOffsetMs == 0
                                        ? null
                                        : () =>
                                              widget.audio.resetLyricsOffset(),
                                    child: Text(
                                      widget.audio.lyricsOffsetMs == 0
                                          ? 'Sync: 0.0s'
                                          : 'Reset (${(widget.audio.lyricsOffsetMs / 1000.0).toStringAsFixed(1)}s)',
                                      style: TextStyle(
                                        color: widget.audio.lyricsOffsetMs == 0
                                            ? Colors.white54
                                            : const Color(0xFF38BDF8),
                                        fontSize: 12,
                                      ),
                                    ),
                                  ),
                                  TextButton(
                                    onPressed: () =>
                                        widget.audio.adjustLyricsOffset(500),
                                    child: const Text(
                                      '+0.5s',
                                      style: TextStyle(
                                        color: Colors.white70,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              Expanded(
                                child: ListView.builder(
                                  controller: _lyricsScrollCtrl,
                                  itemCount: widget.audio.lyrics.length,
                                  itemBuilder: (_, idx) {
                                    final line = widget.audio.lyrics[idx];
                                    final active =
                                        widget.audio.hasSyncedLyrics &&
                                        idx == widget.audio.activeLyricIndex;
                                    final key = _lyricKeys.putIfAbsent(
                                      idx,
                                      () => GlobalKey(),
                                    );
                                    final lineMs =
                                        (line['time_ms'] as num?)?.toInt() ??
                                        (((line['time'] as num?) ?? 0) * 1000)
                                            .round();
                                    return InkWell(
                                      key: key,
                                      borderRadius: BorderRadius.circular(10),
                                      onTap: widget.audio.hasSyncedLyrics
                                          ? () => widget.audio.seek(
                                              Duration(milliseconds: lineMs),
                                            )
                                          : null,
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 10,
                                        ),
                                        child: AnimatedOpacity(
                                          opacity:
                                              (!widget.audio.hasSyncedLyrics ||
                                                  active)
                                              ? 1.0
                                              : 0.42,
                                          duration: const Duration(
                                            milliseconds: 260,
                                          ),
                                          curve: Curves.easeOutCubic,
                                          child: AnimatedDefaultTextStyle(
                                            duration: const Duration(
                                              milliseconds: 260,
                                            ),
                                            curve: Curves.easeOutCubic,
                                            style: TextStyle(
                                              color: Colors.white,
                                              fontSize: active ? 19 : 15,
                                              fontWeight: active
                                                  ? FontWeight.w700
                                                  : FontWeight.w500,
                                            ),
                                            child: Text(line['text'] as String),
                                          ),
                                        ),
                                      ),
                                    );
                                  },
                                ),
                              ),
                            ],
                          )
                  : Center(
                      child: Text(
                        'Plays: ${_trackStats?['plays'] ?? 0}\nSeconds listened: ${_trackStats?['seconds_listened'] ?? 0}s',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                        ),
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
                Text(
                  _fmtDur(widget.audio.position),
                  style: const TextStyle(color: Colors.white70, fontSize: 11),
                ),
                Text(
                  _fmtDur(widget.audio.duration),
                  style: const TextStyle(color: Colors.white70, fontSize: 11),
                ),
              ],
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                IconButton(
                  icon: Icon(
                    Icons.shuffle,
                    color: widget.audio.shuffle
                        ? const Color(0xFF38BDF8)
                        : Colors.white70,
                  ),
                  onPressed: widget.audio.toggleShuffle,
                ),
                IconButton(
                  icon: const Icon(
                    Icons.skip_previous,
                    color: Colors.white,
                    size: 26,
                  ),
                  onPressed: () async {
                    if (_videoMode || _inlinePlayer != null) {
                      await _teardownInlineVideo(exitMode: true);
                    }
                    await widget.audio.previous();
                  },
                ),
                IconButton(
                  icon: const Icon(
                    Icons.replay_10,
                    color: Colors.white70,
                    size: 24,
                  ),
                  onPressed: () {
                    if (_videoMode && _inlinePlayer != null) {
                      final next =
                          (_inlinePlayer!.state.position.inSeconds - 10).clamp(
                            0,
                            _inlinePlayer!.state.duration.inSeconds,
                          );
                      _inlinePlayer!.seek(Duration(seconds: next));
                    } else {
                      widget.audio.seekBy(-10);
                    }
                  },
                ),
                IconButton(
                  icon: Icon(
                    (_videoMode && _inlinePlayer != null
                            ? _inlinePlayer!.state.playing
                            : widget.audio.isPlaying)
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
                  icon: const Icon(
                    Icons.forward_10,
                    color: Colors.white70,
                    size: 24,
                  ),
                  onPressed: () {
                    if (_videoMode && _inlinePlayer != null) {
                      final maxS = _inlinePlayer!.state.duration.inSeconds > 0
                          ? _inlinePlayer!.state.duration.inSeconds
                          : 36000;
                      final next =
                          (_inlinePlayer!.state.position.inSeconds + 10).clamp(
                            0,
                            maxS,
                          );
                      _inlinePlayer!.seek(Duration(seconds: next));
                    } else {
                      widget.audio.seekBy(10);
                    }
                  },
                ),
                IconButton(
                  icon: const Icon(
                    Icons.skip_next,
                    color: Colors.white,
                    size: 26,
                  ),
                  onPressed: () async {
                    if (_videoMode || _inlinePlayer != null) {
                      await _teardownInlineVideo(exitMode: true);
                    }
                    await widget.audio.next();
                  },
                ),
                TextButton(
                  onPressed: widget.audio.cycleRepeat,
                  child: Text(
                    widget.audio.repeatMode.name.toUpperCase(),
                    style: TextStyle(
                      color: widget.audio.repeatMode != RepeatState.off
                          ? const Color(0xFF38BDF8)
                          : Colors.white70,
                    ),
                  ),
                ),
              ],
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                _npTabBtn('UP NEXT', 'queue'),
                _npTabBtn('LYRICS', 'lyrics'),
                _npTabBtn(
                  'STATS',
                  'stats',
                  onTapExtra: () async {
                    if (tid > 0) {
                      final st = await widget.api.getTrackStats(tid);
                      if (mounted) setState(() => _trackStats = st);
                    }
                  },
                ),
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

  void _showSleepTimerSheet(BuildContext context) {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF141418),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Sleep Timer',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 8),
                for (final m in [0, 15, 30, 45, 60])
                  ListTile(
                    dense: true,
                    leading: Icon(
                      m == 0
                          ? Icons.timer_off_outlined
                          : Icons.bedtime_outlined,
                      color: Colors.white70,
                    ),
                    title: Text(
                      m == 0 ? 'Off' : '$m minutes',
                      style: const TextStyle(color: Colors.white),
                    ),
                    onTap: () {
                      widget.audio.setSleepTimerMinutes(m);
                      Navigator.pop(ctx);
                    },
                  ),
                ListTile(
                  dense: true,
                  leading: const Icon(
                    Icons.skip_next_outlined,
                    color: Colors.white70,
                  ),
                  title: const Text(
                    'End of current track',
                    style: TextStyle(color: Colors.white),
                  ),
                  trailing: widget.audio.sleepEndOfTrack
                      ? const Icon(Icons.check, color: Color(0xFF38BDF8))
                      : null,
                  onTap: () {
                    widget.audio.setSleepEndOfTrack();
                    Navigator.pop(ctx);
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _StableTrackCover extends StatefulWidget {
  final CloudApiClient api;
  final int trackId;
  final double size;
  final double radius;
  final double iconSize;
  final Color placeholderColor;

  const _StableTrackCover({
    super.key,
    required this.api,
    required this.trackId,
    required this.size,
    required this.radius,
    required this.iconSize,
    required this.placeholderColor,
  });

  @override
  State<_StableTrackCover> createState() => _StableTrackCoverState();
}

class _StableTrackCoverState extends State<_StableTrackCover> {
  late Widget _cachedImage;

  @override
  void initState() {
    super.initState();
    _cachedImage = _buildImage();
  }

  @override
  void didUpdateWidget(covariant _StableTrackCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.trackId != widget.trackId || oldWidget.size != widget.size) {
      _cachedImage = _buildImage();
    }
  }

  Widget _buildImage() {
    return AuthNetworkImage(
      key: ValueKey('stable_cover_${widget.trackId}'),
      url: widget.api.musicCoverUrl(widget.trackId),
      api: widget.api,
      width: widget.size,
      height: widget.size,
      fit: BoxFit.cover,
      borderRadius: BorderRadius.circular(widget.radius),
      placeholder: (_, _) => Container(
        width: widget.size,
        height: widget.size,
        color: widget.placeholderColor,
        child: Icon(
          Icons.music_note,
          size: widget.iconSize,
          color: Colors.white38,
        ),
      ),
      errorWidget: (_, _, _) => Container(
        width: widget.size,
        height: widget.size,
        color: widget.placeholderColor,
        child: Icon(
          Icons.music_note,
          size: widget.iconSize,
          color: Colors.white38,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => _cachedImage;
}
