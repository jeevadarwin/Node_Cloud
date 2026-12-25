import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'api_client.dart';

enum RepeatState { off, all, one }

class NodeCloudAudioHandler extends BaseAudioHandler with SeekHandler {
  AudioController? _controller;

  void attach(AudioController controller) {
    _controller = controller;
  }

  void updateMedia(MediaItem item) {
    mediaItem.add(item);
  }

  void updatePlayback({
    required bool isPlaying,
    required AudioProcessingState processingState,
    required Duration position,
    required double speed,
  }) {
    playbackState.add(
      PlaybackState(
        controls: [
          MediaControl.skipToPrevious,
          isPlaying ? MediaControl.pause : MediaControl.play,
          MediaControl.skipToNext,
        ],
        systemActions: const {
          MediaAction.seek,
          MediaAction.seekForward,
          MediaAction.seekBackward,
        },
        androidCompactActionIndices: const [0, 1, 2],
        processingState: processingState,
        playing: isPlaying,
        updatePosition: position,
        speed: speed,
      ),
    );
  }

  @override
  Future<void> play() async {
    final c = _controller;
    if (c == null || c.currentTrack == null) return;
    if (!c.isPlaying) c.togglePlay();
  }

  @override
  Future<void> pause() async {
    final c = _controller;
    if (c == null || c.currentTrack == null) return;
    if (c.isPlaying) c.togglePlay();
  }

  @override
  Future<void> stop() async {
    await _controller?.stopAndClose();
    playbackState.add(
      playbackState.value.copyWith(
        playing: false,
        processingState: AudioProcessingState.idle,
      ),
    );
  }

  @override
  Future<void> seek(Duration position) async {
    await _controller?.seek(position);
  }

  @override
  Future<void> skipToNext() async {
    await _controller?.next();
  }

  @override
  Future<void> skipToPrevious() async {
    await _controller?.previous();
  }

  @override
  Future<void> setSpeed(double speed) async {
    await _controller?.setPlaybackSpeed(speed);
  }
}

class AudioController extends ChangeNotifier {
  final CloudApiClient api;
  final NodeCloudAudioHandler? audioHandler;
  final AudioPlayer player = AudioPlayer();
  mk.Player? _mkPlayer;
  bool _useMediaKit = false;
  bool get usingMediaKit => _useMediaKit;
  String? _currentStreamUrl;
  MediaItem? _activeMediaItem;

  List<Map<String, dynamic>> queue = [];
  int currentIndex = -1;
  bool shuffle = false;
  RepeatState repeatMode = RepeatState.off;
  double speed = 1.0;

  List<Map<String, dynamic>> lyrics = [];
  int activeLyricIndex = -1;

  Duration position = Duration.zero;
  Duration duration = Duration.zero;
  bool isPlaying = false;
  bool isLoading = false;
  String? lastError;
  String? fallbackNotice;

  bool _completedCurrentPlay = false;
  bool _handlingCompletion = false;
  int _playSeq = 0;
  DateTime? _lastHeartbeatAt;
  Timer? _heartbeatTimer;

  Map<String, dynamic>? get currentTrack =>
      (currentIndex >= 0 && currentIndex < queue.length) ? queue[currentIndex] : null;

  AudioController(this.api, {this.audioHandler}) {
    audioHandler?.attach(this);
    player.positionStream.listen((pos) {
      if (_useMediaKit) return;
      position = pos;
      _updateLyricAndCompletion(pos);
      notifyListeners();
    });
    player.durationStream.listen((dur) {
      if (_useMediaKit) return;
      if (dur != null) {
        duration = dur;
        if (_activeMediaItem != null && dur > Duration.zero) {
          _activeMediaItem = _activeMediaItem!.copyWith(duration: dur);
          audioHandler?.updateMedia(_activeMediaItem!);
        }
        _syncPlaybackState();
        notifyListeners();
      }
    });
    player.playerStateStream.listen((st) {
      if (_useMediaKit) return;
      final wasPlaying = isPlaying;
      isPlaying = st.playing;
      if (isPlaying) lastError = null;
      isLoading = st.processingState == ProcessingState.loading ||
          st.processingState == ProcessingState.buffering;
      if (isPlaying && !wasPlaying) {
        _lastHeartbeatAt = DateTime.now();
      } else if (!isPlaying && wasPlaying) {
        _flushHeartbeat();
      }
      _syncPlaybackState(justAudioState: st.processingState);
      if (st.processingState == ProcessingState.completed && !_handlingCompletion) {
        _handlingCompletion = true;
        _flushHeartbeat();
        unawaited(next());
      }
      notifyListeners();
    });

    player.playbackEventStream.listen((_) {}, onError: (Object e, StackTrace st) {
      if (!_useMediaKit && _currentStreamUrl != null) {
        _fallbackToMediaKit(_currentStreamUrl!, e.toString(), _playSeq);
      } else {
        isLoading = false;
        lastError = e.toString();
        notifyListeners();
      }
    });

    _heartbeatTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (isPlaying && currentTrack != null) {
        _flushHeartbeat();
      }
    });
  }

  Future<void> playFromQueue(Map<String, dynamic> track, List<dynamic> list) async {
    _flushHeartbeat();
    queue = list.map((e) => Map<String, dynamic>.from(e as Map)).toList();
    currentIndex = queue.indexWhere(
      (t) => t['rel_path'] == track['rel_path'] && t['drive'] == track['drive'],
    );
    if (currentIndex < 0) {
      queue = [Map<String, dynamic>.from(track)];
      currentIndex = 0;
    }
    await _startCurrent();
  }

  Future<void> playAtIndex(int idx) async {
    if (idx < 0 || idx >= queue.length) return;
    _flushHeartbeat();
    currentIndex = idx;
    await _startCurrent();
  }

  mk.Player _ensureMkPlayer() {
    if (_mkPlayer != null) return _mkPlayer!;
    final p = mk.Player();
    p.stream.position.listen((pos) {
      if (!_useMediaKit) return;
      position = pos;
      _updateLyricAndCompletion(pos);
      notifyListeners();
    });
    p.stream.duration.listen((dur) {
      if (!_useMediaKit) return;
      if (dur > Duration.zero) {
        duration = dur;
        if (_activeMediaItem != null) {
          _activeMediaItem = _activeMediaItem!.copyWith(duration: dur);
          audioHandler?.updateMedia(_activeMediaItem!);
        }
        _syncPlaybackState();
        notifyListeners();
      }
    });
    p.stream.playing.listen((playing) {
      if (!_useMediaKit) return;
      final wasPlaying = isPlaying;
      isPlaying = playing;
      if (playing) {
        isLoading = false;
        lastError = null;
      }
      if (isPlaying && !wasPlaying) {
        _lastHeartbeatAt = DateTime.now();
      } else if (!isPlaying && wasPlaying) {
        _flushHeartbeat();
      }
      _syncPlaybackState();
      notifyListeners();
    });
    p.stream.buffering.listen((buf) {
      if (!_useMediaKit) return;
      isLoading = buf;
      _syncPlaybackState();
      notifyListeners();
    });
    p.stream.completed.listen((done) {
      if (!_useMediaKit || !done || _handlingCompletion) return;
      _handlingCompletion = true;
      _flushHeartbeat();
      unawaited(next());
    });
    p.stream.error.listen((err) {
      if (!_useMediaKit || err.isEmpty || isPlaying) return;
      isLoading = false;
      lastError = err;
      notifyListeners();
    });
    _mkPlayer = p;
    return p;
  }

  Future<void> _fallbackToMediaKit(String url, [String? reason, int? seq]) async {
    if (seq != null && seq != _playSeq) return;
    debugPrint('[AudioController] Falling back to media_kit: $reason ($url)');
    _useMediaKit = true;
    lastError = null;
    fallbackNotice = 'Fallback to media_kit: ${reason ?? "format error"}';
    isLoading = true;
    notifyListeners();
    try {
      await player.stop();
    } catch (_) {}
    if (seq != null && seq != _playSeq) return;
    try {
      final p = _ensureMkPlayer();
      await p.open(mk.Media(url), play: true);
      if (seq != null && seq != _playSeq) {
        await p.stop();
        return;
      }
      await p.setRate(speed);
      _syncPlaybackState();
    } catch (e) {
      isLoading = false;
      lastError = e.toString();
      notifyListeners();
    }
  }

  Future<void> _startCurrent() async {
    final track = currentTrack;
    if (track == null) return;
    final seq = ++_playSeq;
    _handlingCompletion = false;
    _completedCurrentPlay = false;
    activeLyricIndex = -1;
    lyrics = [];
    lastError = null;
    isLoading = true;
    _useMediaKit = false;
    notifyListeners();

    try {
      await player.stop();
    } catch (_) {}
    if (seq != _playSeq) return;
    try {
      await _mkPlayer?.stop();
    } catch (_) {}
    if (seq != _playSeq) return;
    position = Duration.zero;
    duration = Duration.zero;

    final drive = track['drive']?.toString() ?? '';
    final relPath = track['rel_path']?.toString() ?? '';
    if (drive.isEmpty || relPath.isEmpty) {
      isLoading = false;
      lastError = 'Missing track path';
      notifyListeners();
      return;
    }

    final url = api.streamUrl(drive, relPath);
    _currentStreamUrl = url;
    final tid = (track['id'] as num?)?.toInt();
    final durSec = ((track['duration'] as num?) ?? 0).round();
    final itemTitle = ((track['title'] as String?)?.trim().isNotEmpty == true)
        ? (track['title'] as String).trim()
        : ((track['filename'] as String?)?.trim().isNotEmpty == true ? (track['filename'] as String).trim() : 'Track');
    final itemArtist = ((track['artist'] as String?)?.trim().isNotEmpty == true)
        ? (track['artist'] as String).trim()
        : 'Unknown Artist';
    final itemAlbum = ((track['album'] as String?)?.trim().isNotEmpty == true)
        ? (track['album'] as String).trim()
        : 'Local Cloud';

    Uri? artUri;
    if (tid != null && tid > 0) {
      final coverUrl = api.musicCoverUrl(tid);
      artUri = Uri.parse(coverUrl);
      if (!kIsWeb) {
        try {
          final localFile = File('${Directory.systemTemp.path}/nodecloud_cover_$tid.webp');
          if (await localFile.exists() && await localFile.length() > 0) {
            artUri = Uri.file(localFile.path);
          } else {
            final resp = await http.get(Uri.parse(coverUrl)).timeout(const Duration(seconds: 3));
            if (resp.statusCode == 200 && resp.bodyBytes.isNotEmpty) {
              await localFile.writeAsBytes(resp.bodyBytes);
              artUri = Uri.file(localFile.path);
            }
          }
        } catch (_) {}
      }
    }

    final item = MediaItem(
      id: '$drive:$relPath',
      title: itemTitle,
      artist: itemArtist,
      album: itemAlbum,
      duration: durSec > 0 ? Duration(seconds: durSec) : null,
      artUri: artUri,
    );
    _activeMediaItem = item;
    audioHandler?.updateMedia(item);
    _syncPlaybackState();

    try {
      await player.setAudioSource(AudioSource.uri(Uri.parse(url)));
      if (seq != _playSeq) return;
      await player.setSpeed(speed);
      if (seq != _playSeq) return;
      unawaited(player.play());
    } catch (e) {
      await _fallbackToMediaKit(url, e.toString(), seq);
    }

    if (seq != _playSeq) return;
    if (tid != null && tid > 0) {
      try {
        final rawLyrics = await api.getLyrics(tid);
        if (seq != _playSeq) return;
        lyrics = rawLyrics.map((e) => Map<String, dynamic>.from(e as Map)).toList();
        notifyListeners();
      } catch (_) {}
    }
  }

  void togglePlay() {
    if (currentTrack == null) return;
    if (_useMediaKit) {
      _mkPlayer?.playOrPause();
      return;
    }
    if (isPlaying) {
      player.pause();
    } else {
      player.play();
    }
  }

  Future<void> previous() async {
    if (queue.isEmpty) return;
    _flushHeartbeat();
    currentIndex = currentIndex <= 0 ? queue.length - 1 : currentIndex - 1;
    await _startCurrent();
  }

  Future<void> next() async {
    if (queue.isEmpty) return;
    _flushHeartbeat();
    if (repeatMode == RepeatState.one) {
      _handlingCompletion = false;
      if (_useMediaKit) {
        await _mkPlayer?.seek(Duration.zero);
        await _mkPlayer?.play();
      } else {
        await player.seek(Duration.zero);
        unawaited(player.play());
      }
      return;
    }
    if (shuffle && queue.length > 1) {
      int r = currentIndex;
      final rng = Random();
      while (r == currentIndex) {
        r = rng.nextInt(queue.length);
      }
      currentIndex = r;
    } else {
      if (currentIndex >= queue.length - 1 && repeatMode == RepeatState.off) {
        return;
      }
      currentIndex = (currentIndex + 1) % queue.length;
    }
    await _startCurrent();
  }

  Future<void> seek(Duration pos) async {
    if (_useMediaKit) {
      await _mkPlayer?.seek(pos);
    } else {
      await player.seek(pos);
    }
    position = pos;
    _syncPlaybackState();
  }

  Future<void> seekBy(int deltaSeconds) async {
    final maxSec = duration.inSeconds > 0 ? duration.inSeconds : 36000;
    final nextSec = (position.inSeconds + deltaSeconds).clamp(0, maxSec);
    await seek(Duration(seconds: nextSec));
  }

  void toggleShuffle() {
    shuffle = !shuffle;
    notifyListeners();
  }

  void cycleRepeat() {
    const vals = RepeatState.values;
    repeatMode = vals[(vals.indexOf(repeatMode) + 1) % vals.length];
    notifyListeners();
  }

  Future<void> cycleSpeed() async {
    const speeds = [1.0, 1.25, 1.5];
    speed = speeds[(speeds.indexOf(speed) + 1) % speeds.length];
    await setPlaybackSpeed(speed);
  }

  Future<void> setPlaybackSpeed(double nextSpeed) async {
    speed = nextSpeed;
    if (_useMediaKit) {
      await _mkPlayer?.setRate(speed);
    } else {
      await player.setSpeed(speed);
    }
    notifyListeners();
  }

  Future<void> playExternalUrl({
    required String id,
    required String url,
    required String title,
    required String artist,
    required String album,
    Duration? startPosition,
    int? durationSeconds,
    double? playbackSpeed,
  }) async {
    _flushHeartbeat();
    _completedCurrentPlay = true; // don't send music heartbeat for audiobook streams
    activeLyricIndex = -1;
    lyrics = [];
    lastError = null;
    isLoading = true;
    _useMediaKit = false;
    _currentStreamUrl = url;
    if (playbackSpeed != null) speed = playbackSpeed;
    queue = [
      {
        'id': -1,
        'title': title,
        'artist': artist,
        'album': album,
        'drive': '',
        'rel_path': url,
        'duration': durationSeconds ?? 0,
      }
    ];
    currentIndex = 0;
    notifyListeners();

    try {
      await player.stop();
    } catch (_) {}
    try {
      await _mkPlayer?.stop();
    } catch (_) {}
    position = Duration.zero;
    duration = Duration.zero;

    final item = MediaItem(
      id: id,
      title: title,
      artist: artist,
      album: album,
      duration: (durationSeconds ?? 0) > 0 ? Duration(seconds: durationSeconds!) : null,
    );
    _activeMediaItem = item;
    audioHandler?.updateMedia(item);
    _syncPlaybackState();

    try {
      await player.setAudioSource(
        AudioSource.uri(Uri.parse(url)),
        initialPosition: startPosition,
      );
      await player.setSpeed(speed);
      unawaited(player.play());
    } catch (e) {
      await _fallbackToMediaKit(url, e.toString());
      if (startPosition != null && startPosition > Duration.zero) {
        await seek(startPosition);
      }
    }
  }

  void moveNextInQueue(int idx) {
    if (idx == currentIndex || idx < 0 || idx >= queue.length) return;
    final item = queue.removeAt(idx);
    final insertAt = idx < currentIndex ? currentIndex : currentIndex + 1;
    queue.insert(insertAt, item);
    if (idx < currentIndex) currentIndex--;
    notifyListeners();
  }

  void removeFromQueue(int idx) {
    if (idx == currentIndex || idx < 0 || idx >= queue.length) return;
    queue.removeAt(idx);
    if (idx < currentIndex) currentIndex--;
    notifyListeners();
  }

  Future<void> stopAndClose() async {
    _flushHeartbeat();
    _useMediaKit = false;
    _currentStreamUrl = null;
    _activeMediaItem = null;
    await player.stop();
    await _mkPlayer?.stop();
    queue = [];
    currentIndex = -1;
    position = Duration.zero;
    duration = Duration.zero;
    isPlaying = false;
    isLoading = false;
    audioHandler?.updatePlayback(
      isPlaying: false,
      processingState: AudioProcessingState.idle,
      position: Duration.zero,
      speed: speed,
    );
    notifyListeners();
  }

  void _syncPlaybackState({ProcessingState? justAudioState}) {
    if (audioHandler == null) return;
    AudioProcessingState procState;
    if (justAudioState != null) {
      switch (justAudioState) {
        case ProcessingState.idle:
          procState = AudioProcessingState.idle;
          break;
        case ProcessingState.loading:
          procState = AudioProcessingState.loading;
          break;
        case ProcessingState.buffering:
          procState = AudioProcessingState.buffering;
          break;
        case ProcessingState.ready:
          procState = AudioProcessingState.ready;
          break;
        case ProcessingState.completed:
          procState = AudioProcessingState.completed;
          break;
      }
    } else if (isLoading) {
      procState = AudioProcessingState.buffering;
    } else if (currentTrack != null) {
      procState = AudioProcessingState.ready;
    } else {
      procState = AudioProcessingState.idle;
    }
    audioHandler!.updatePlayback(
      isPlaying: isPlaying,
      processingState: procState,
      position: position,
      speed: speed,
    );
  }

  void updateLyricForPosition(Duration pos) {
    _updateLyricAndCompletion(pos);
  }

  void _updateLyricAndCompletion(Duration pos) {
    final track = currentTrack;
    if (track == null) return;
    final durSec = duration.inSeconds;
    final curSec = pos.inMilliseconds / 1000.0;

    if (durSec > 0 && curSec >= durSec * 0.85 && !_completedCurrentPlay) {
      _completedCurrentPlay = true;
      final tid = track['id'] as int?;
      if (tid != null && tid > 0) {
        api.sendHeartbeat(tid, 0, true);
      }
    }

    if (lyrics.isNotEmpty) {
      int idx = -1;
      for (int i = 0; i < lyrics.length; i++) {
        if (curSec >= (lyrics[i]['time'] as num).toDouble()) {
          idx = i;
        } else {
          break;
        }
      }
      if (idx != activeLyricIndex) {
        activeLyricIndex = idx;
      }
    }
  }

  void _flushHeartbeat() {
    final track = currentTrack;
    final last = _lastHeartbeatAt;
    _lastHeartbeatAt = DateTime.now();
    if (track == null || last == null) return;
    final tid = track['id'] as int?;
    if (tid == null || tid <= 0) return;
    final delta = DateTime.now().difference(last).inSeconds.clamp(0, 30);
    if (delta > 0) {
      api.sendHeartbeat(tid, delta, false);
    }
  }

  @override
  void dispose() {
    _heartbeatTimer?.cancel();
    player.dispose();
    _mkPlayer?.dispose();
    super.dispose();
  }
}
