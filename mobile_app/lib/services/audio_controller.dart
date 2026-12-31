import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:shared_preferences/shared_preferences.dart';

import 'api_client.dart';
import 'audio_stream_cache.dart';
import 'offline_music_service.dart';
import '../widgets/auth_network_image.dart';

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
    await c.play();
  }

  @override
  Future<void> pause() async {
    final c = _controller;
    if (c == null || c.currentTrack == null) return;
    await c.pause();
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
  static const String _statePrefKey = 'nodecloud_music_state_v1';
  static const String _prefCrossfade = 'nodecloud_crossfade_sec';
  static const String _prefEqEnabled = 'nodecloud_eq_enabled';
  static const String _prefEqPreset = 'nodecloud_eq_preset';
  static const String _prefEqBands = 'nodecloud_eq_bands';
  static const String _prefVolNorm = 'nodecloud_vol_norm';

  static const Map<String, List<double>> eqPresets = {
    'Flat': [0.0, 0.0, 0.0, 0.0, 0.0],
    'Bass Boost': [5.5, 3.5, 0.0, -0.5, 0.5],
    'Vocal': [-2.0, -0.5, 4.0, 3.5, 0.5],
    'Rock': [4.0, 2.0, -1.5, 2.5, 4.0],
    'Pop': [-1.0, 2.0, 4.0, 2.0, -1.0],
    'Jazz': [3.0, 1.0, -1.5, 2.0, 3.5],
  };

  final CloudApiClient api;
  final NodeCloudAudioHandler? audioHandler;
  final OfflineMusicService? offlineMusic;
  final AudioStreamCache streamCache;

  @visibleForTesting
  static const AudioLoadConfiguration defaultLoadConfiguration =
      AudioLoadConfiguration(
        androidLoadControl: AndroidLoadControl(
          minBufferDuration: Duration(seconds: 30),
          maxBufferDuration: Duration(seconds: 90),
          bufferForPlaybackDuration: Duration(milliseconds: 1500),
          bufferForPlaybackAfterRebufferDuration: Duration(seconds: 4),
          prioritizeTimeOverSizeThresholds: true,
        ),
      );

  AndroidEqualizer? _androidEq;
  AndroidLoudnessEnhancer? _androidLoudness;
  final AudioPlayer Function({bool attachEffects})? debugPlayerFactory;
  late AudioPlayer player;
  AudioPlayer? _deckB;
  int? _gaplessNextIndex;
  bool _crossfading = false;
  Timer? _crossfadeTimer;

  final List<StreamSubscription<dynamic>> _playerSubs = [];
  final List<StreamSubscription<dynamic>> _mkSubs = [];
  int _loadedSeq = 0;
  bool _hasLoadedSource = false;
  ProcessingState? _lastJustAudioState;
  bool _lastMkCompleted = false;
  bool _disposed = false;

  @override
  void notifyListeners() {
    if (!_disposed) {
      super.notifyListeners();
    }
  }

  int crossfadeSeconds = 0;
  bool eqEnabled = false;
  String eqPreset = 'Flat';
  List<double> eqBandGains = [];
  List<String> eqBandLabels = [];
  double eqMinDb = -15.0;
  double eqMaxDb = 15.0;
  bool volumeNormalization = false;
  bool get hasAndroidAudioEffects =>
      !kIsWeb && Platform.isAndroid && _androidEq != null;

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
  bool hasSyncedLyrics = false;
  int lyricsOffsetMs = 0;
  int activeLyricIndex = -1;

  Duration position = Duration.zero;
  Duration duration = Duration.zero;
  bool isPlaying = false;
  bool isLoading = false;
  String? lastError;
  String? fallbackNotice;

  final StreamController<String> _skippedNoticeCtrl =
      StreamController<String>.broadcast();
  Stream<String> get skippedNoticeStream => _skippedNoticeCtrl.stream;
  int _consecutiveFailures = 0;
  DateTime? _lastRemoteSyncAt;

  Timer? _sleepTimer;
  Duration? sleepRemaining;
  bool sleepEndOfTrack = false;
  bool get hasSleepTimer => sleepEndOfTrack || sleepRemaining != null;
  String get sleepTimerLabel {
    if (sleepEndOfTrack) return 'End of track';
    final rem = sleepRemaining;
    if (rem == null) return 'Off';
    final m = rem.inMinutes;
    final s = rem.inSeconds % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  bool _completedCurrentPlay = false;
  bool _handlingCompletion = false;
  int _playSeq = 0;
  int _handoffRecoveryCount = 0;
  bool _recoveringHandoff = false;
  Timer? _bufferingWatchdog;
  Future<void> Function()? _externalVideoStopper;
  DateTime? _lastHeartbeatAt;
  Timer? _heartbeatTimer;

  bool get hasExternalVideoStopper => _externalVideoStopper != null;

  void setExternalVideoStopper(Future<void> Function()? stopper) {
    _externalVideoStopper = stopper;
  }

  Future<void> stopExternalVideoIfActive() async {
    final stopper = _externalVideoStopper;
    if (stopper == null) return;
    _externalVideoStopper = null;
    try {
      await stopper();
    } catch (_) {}
  }

  Map<String, dynamic>? get currentTrack =>
      (currentIndex >= 0 && currentIndex < queue.length)
      ? queue[currentIndex]
      : null;

  static Map<String, dynamic> _sanitizeTrackForQueue(Map<String, dynamic> raw) {
    final copy = Map<String, dynamic>.from(raw);
    final drive = copy['drive']?.toString() ?? '';
    final relPath = copy['rel_path']?.toString() ?? '';
    if (drive.isNotEmpty && relPath.isNotEmpty) {
      for (final key in const [
        'stream_url',
        'cover_url',
        'thumbnail_url',
        'art_uri',
      ]) {
        final v = copy[key]?.toString() ?? '';
        if (v.startsWith('http://') || v.startsWith('https://')) {
          copy.remove(key);
        }
      }
    }
    return copy;
  }

  static bool _isNetworkOrRouteError(String reason) {
    final low = reason.toLowerCase();
    for (final kw in const [
      'socket',
      'timeout',
      'timed out',
      'connection',
      'network',
      'handshake',
      'broken pipe',
      'reset',
      'unreachable',
      'failed host',
      '502',
      '503',
      '504',
      'bad gateway',
      'unable to connect',
      'ioexception',
      'httpdatasource',
    ]) {
      if (low.contains(kw)) return true;
    }
    return false;
  }

  AudioPlayer _createAudioPlayer({bool attachEffects = false}) {
    if (debugPlayerFactory != null) {
      return debugPlayerFactory!(attachEffects: attachEffects);
    }
    if (attachEffects && !kIsWeb && Platform.isAndroid) {
      _androidEq ??= AndroidEqualizer();
      _androidLoudness ??= AndroidLoudnessEnhancer();
      return AudioPlayer(
        audioLoadConfiguration: defaultLoadConfiguration,
        audioPipeline: AudioPipeline(
          androidAudioEffects: [_androidEq!, _androidLoudness!],
        ),
      );
    }
    return AudioPlayer(audioLoadConfiguration: defaultLoadConfiguration);
  }

  void _cancelPlayerSubs() {
    for (final sub in _playerSubs) {
      unawaited(sub.cancel());
    }
    _playerSubs.clear();
  }

  void _cancelMkSubs() {
    for (final sub in _mkSubs) {
      unawaited(sub.cancel());
    }
    _mkSubs.clear();
  }

  Future<void> _stopAllEngines({bool keepActivePlayer = false}) async {
    _bufferingWatchdog?.cancel();
    _bufferingWatchdog = null;
    _crossfadeTimer?.cancel();
    _crossfadeTimer = null;
    _crossfading = false;
    _gaplessNextIndex = null;
    _hasLoadedSource = false;
    _lastJustAudioState = null;
    _lastMkCompleted = false;
    if (!keepActivePlayer) {
      try {
        await player.stop();
      } catch (_) {}
    }
    try {
      await _deckB?.stop();
      await _deckB?.setVolume(1.0);
    } catch (_) {}
    try {
      await _mkPlayer?.stop();
    } catch (_) {}
  }

  String _trackIdentityKey(Map<String, dynamic> track) {
    final tid = (track['id'] as num?)?.toInt() ?? 0;
    final drive = track['drive']?.toString() ?? '';
    final relPath = track['rel_path']?.toString() ?? '';
    return '$tid|$drive|$relPath';
  }

  bool _isVideoContainer(String relPath) {
    final low = relPath.toLowerCase();
    return low.endsWith('.mp4') ||
        low.endsWith('.mkv') ||
        low.endsWith('.webm') ||
        low.endsWith('.m4v');
  }

  Future<void> _invalidateGaplessNext() async {
    _gaplessNextIndex = null;
    if (!_useMediaKit && _hasLoadedSource) {
      try {
        final len = player.audioSources.length;
        if (len > 1) {
          await player.removeAudioSourceRange(1, len);
        }
      } catch (_) {}
    }
  }

  @visibleForTesting
  int? get debugGaplessNextIndex => _gaplessNextIndex;

  Future<void> _syncFromPlayerTag(MediaItem tag, int seq) async {
    if (seq != _playSeq || _useMediaKit) return;
    final cur = currentTrack;
    final curKey = cur != null ? _trackIdentityKey(cur) : '';
    if (tag.id == curKey) return;

    final nextIdx = _gaplessNextIndex;
    if (nextIdx != null &&
        nextIdx >= 0 &&
        nextIdx < queue.length &&
        _trackIdentityKey(queue[nextIdx]) == tag.id) {
      await _handleGaplessAdvance();
      return;
    }

    final matchedIdx = queue.indexWhere((t) => _trackIdentityKey(t) == tag.id);
    if (matchedIdx >= 0) {
      _gaplessNextIndex = null;
      _flushHeartbeat();
      currentIndex = matchedIdx;
      _completedCurrentPlay = false;
      activeLyricIndex = -1;
      lyrics = [];
      hasSyncedLyrics = false;
      lyricsOffsetMs = 0;
      final track = queue[matchedIdx];
      final item = await _mediaItemForTrack(track);
      if (seq != _playSeq) return;
      _activeMediaItem = item;
      audioHandler?.updateMedia(item);
      await _applyTrackNormalization(track);
      _syncPlaybackState();
      notifyListeners();
    } else if (cur != null) {
      await _startCurrent();
    }
  }

  void _attachPlayerListeners(AudioPlayer p) {
    _cancelPlayerSubs();
    _playerSubs.add(
      p.positionStream.listen((pos) {
        if (p != player ||
            _useMediaKit ||
            !_hasLoadedSource ||
            _loadedSeq != _playSeq) {
          return;
        }
        position = pos;
        _updateLyricAndCompletion(pos);
        if (crossfadeSeconds > 0 &&
            isPlaying &&
            !_crossfading &&
            repeatMode != RepeatState.one &&
            duration > Duration(seconds: crossfadeSeconds + 2) &&
            pos >= duration - Duration(seconds: crossfadeSeconds)) {
          final nextIdx = _peekNextIndex();
          if (nextIdx != null) {
            unawaited(_beginCrossfade(nextIdx));
          }
        }
        notifyListeners();
      }),
    );
    _playerSubs.add(
      p.durationStream.listen((dur) {
        if (p != player ||
            _useMediaKit ||
            !_hasLoadedSource ||
            _loadedSeq != _playSeq) {
          return;
        }
        if (dur != null) {
          duration = dur;
          if (_activeMediaItem != null && dur > Duration.zero) {
            _activeMediaItem = _activeMediaItem!.copyWith(duration: dur);
            audioHandler?.updateMedia(_activeMediaItem!);
          }
          _syncPlaybackState();
          notifyListeners();
        }
      }),
    );
    _playerSubs.add(
      p.currentIndexStream.listen((idx) {
        if (p != player ||
            _useMediaKit ||
            _crossfading ||
            !_hasLoadedSource ||
            _loadedSeq != _playSeq) {
          return;
        }
        if (idx != null && idx > 0 && _gaplessNextIndex != null) {
          unawaited(_handleGaplessAdvance());
        } else {
          final tag = p.sequenceState.currentSource?.tag;
          if (tag is MediaItem) {
            unawaited(_syncFromPlayerTag(tag, _playSeq));
          }
        }
      }),
    );
    _playerSubs.add(
      p.sequenceStateStream.listen((seqState) {
        if (p != player ||
            _useMediaKit ||
            _crossfading ||
            !_hasLoadedSource ||
            _loadedSeq != _playSeq) {
          return;
        }
        final tag = seqState.currentSource?.tag;
        if (tag is MediaItem) {
          unawaited(_syncFromPlayerTag(tag, _playSeq));
        }
      }),
    );
    _playerSubs.add(
      p.playerStateStream.listen((st) {
        if (p != player || _useMediaKit) return;
        final prevState = _lastJustAudioState;
        _lastJustAudioState = st.processingState;
        if (!_hasLoadedSource || _loadedSeq != _playSeq) return;
        final wasPlaying = isPlaying;
        isPlaying = st.playing;
        if (isPlaying) {
          lastError = null;
          _consecutiveFailures = 0;
        }
        isLoading =
            st.processingState == ProcessingState.loading ||
            st.processingState == ProcessingState.buffering;
        if (isPlaying && !wasPlaying) {
          _lastHeartbeatAt = DateTime.now();
        } else if (!isPlaying && wasPlaying) {
          _flushHeartbeat();
          unawaited(persistState());
        }
        _syncPlaybackState(justAudioState: st.processingState);
        // Only auto-advance on genuine edge transition INTO ProcessingState.completed from an active playing/ready/buffering state
        final transitionedToCompleted =
            st.processingState == ProcessingState.completed &&
            prevState != ProcessingState.completed &&
            (prevState == ProcessingState.ready ||
                prevState == ProcessingState.buffering ||
                wasPlaying);
        if (transitionedToCompleted && !_handlingCompletion && !_crossfading) {
          _handlingCompletion = true;
          _flushHeartbeat();
          if (sleepEndOfTrack) {
            sleepEndOfTrack = false;
            unawaited(player.pause());
            notifyListeners();
          } else {
            unawaited(next());
          }
        }
        _bufferingWatchdog?.cancel();
        if (st.processingState == ProcessingState.buffering &&
            st.playing &&
            api.endpointManager.canFailover &&
            _handoffRecoveryCount < 2 &&
            !_recoveringHandoff) {
          final watchSeq = _playSeq;
          _bufferingWatchdog = Timer(const Duration(seconds: 12), () {
            if (!_disposed &&
                watchSeq == _playSeq &&
                !_recoveringHandoff &&
                player.processingState == ProcessingState.buffering) {
              unawaited(_attemptHandoffRecovery('Buffering stall', watchSeq));
            }
          });
        }
        notifyListeners();
      }),
    );

    _playerSubs.add(
      p.playbackEventStream.listen(
        (_) {},
        onError: (Object e, StackTrace st) {
          if (p != player || _loadedSeq != _playSeq) return;
          unawaited(_handleJustAudioError(e.toString(), _playSeq));
        },
      ),
    );
  }

  Future<void> _handleJustAudioError(String reason, int seq) async {
    if (_disposed || seq != _playSeq) return;
    if (await _attemptHandoffRecovery(reason, seq)) {
      return;
    }
    if (_disposed || seq != _playSeq) return;
    if (!_useMediaKit && _currentStreamUrl != null) {
      await _fallbackToMediaKit(_currentStreamUrl!, reason, seq);
    } else {
      isLoading = false;
      lastError = reason;
      notifyListeners();
    }
  }

  Future<bool> _attemptHandoffRecovery(String reason, int seq) async {
    if (_disposed ||
        seq != _playSeq ||
        _recoveringHandoff ||
        _handoffRecoveryCount >= 2 ||
        api.isAuthSuspended) {
      return false;
    }
    final low = reason.toLowerCase();
    if (low.contains('401') || low.contains('403') || low.contains('404')) {
      return false;
    }
    if (!api.endpointManager.canFailover && !_isNetworkOrRouteError(reason)) {
      return false;
    }
    final track = currentTrack;
    if (track == null) return false;
    final drive = track['drive']?.toString() ?? '';
    final relPath = track['rel_path']?.toString() ?? '';
    if (drive.isEmpty || relPath.isEmpty) return false;
    final tid = (track['id'] as num?)?.toInt();
    final localPath = (tid != null && tid > 0 && offlineMusic != null)
        ? offlineMusic!.localAudioPath(
            tid,
            expectedRelPath: relPath,
            expectedFileHash: track['file_hash']?.toString(),
          )
        : null;
    if (localPath != null && File(localPath).existsSync()) return false;

    _recoveringHandoff = true;
    _handoffRecoveryCount++;
    final lastPos = position;
    final resumePlay = isPlaying || isLoading || _hasLoadedSource;
    try {
      isLoading = true;
      notifyListeners();
      await api.endpointManager.refreshRoute();
      if (_disposed || seq != _playSeq) return false;
      await _startCurrent(
        autoPlay: resumePlay,
        initialPosition: lastPos > Duration.zero ? lastPos : null,
        resetRecovery: false,
      );
      return true;
    } catch (_) {
      return false;
    } finally {
      _recoveringHandoff = false;
    }
  }

  AudioController(
    this.api, {
    this.audioHandler,
    this.offlineMusic,
    AudioStreamCache? streamCache,
    @visibleForTesting this.debugPlayerFactory,
    @visibleForTesting bool loadPreferences = true,
  }) : streamCache = streamCache ?? AudioStreamCache() {
    audioHandler?.attach(this);
    player = _createAudioPlayer(attachEffects: true);
    _attachPlayerListeners(player);
    if (loadPreferences) {
      unawaited(_loadAudioPreferences());
    }

    _heartbeatTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (isPlaying && currentTrack != null) {
        _flushHeartbeat();
        final now = DateTime.now();
        if (_lastRemoteSyncAt == null ||
            now.difference(_lastRemoteSyncAt!).inSeconds >= 15) {
          _lastRemoteSyncAt = now;
          unawaited(persistState());
        }
      }
    });
  }

  @visibleForTesting
  void debugAttachDeckForTest(AudioPlayer testDeck, {bool markLoaded = true}) {
    _deckB = player;
    player = testDeck;
    _loadedSeq = _playSeq;
    _hasLoadedSource = markLoaded;
    _useMediaKit = false;
    _attachPlayerListeners(player);
  }

  Future<void> playFromQueue(
    Map<String, dynamic> track,
    List<dynamic> list, {
    Duration? initialPosition,
  }) async {
    _flushHeartbeat();
    _consecutiveFailures = 0;
    queue = list
        .map((e) => _sanitizeTrackForQueue(Map<String, dynamic>.from(e as Map)))
        .toList();
    currentIndex = queue.indexWhere(
      (t) => t['rel_path'] == track['rel_path'] && t['drive'] == track['drive'],
    );
    if (currentIndex < 0) {
      queue = [_sanitizeTrackForQueue(Map<String, dynamic>.from(track))];
      currentIndex = 0;
    }
    await _startCurrent(initialPosition: initialPosition);
  }

  Future<void> playAtIndex(int idx) async {
    if (idx < 0 || idx >= queue.length) return;
    _flushHeartbeat();
    currentIndex = idx;
    await _startCurrent();
  }

  mk.Player _ensureMkPlayer() {
    if (_mkPlayer != null) return _mkPlayer!;
    _cancelMkSubs();
    final p = mk.Player(
      configuration: const mk.PlayerConfiguration(bufferSize: 16 * 1024 * 1024),
    );
    _mkSubs.add(
      p.stream.position.listen((pos) {
        if (!_useMediaKit ||
            _mkPlayer != p ||
            !_hasLoadedSource ||
            _loadedSeq != _playSeq) {
          return;
        }
        position = pos;
        _updateLyricAndCompletion(pos);
        notifyListeners();
      }),
    );
    _mkSubs.add(
      p.stream.duration.listen((dur) {
        if (!_useMediaKit ||
            _mkPlayer != p ||
            !_hasLoadedSource ||
            _loadedSeq != _playSeq) {
          return;
        }
        if (dur > Duration.zero) {
          duration = dur;
          if (_activeMediaItem != null) {
            _activeMediaItem = _activeMediaItem!.copyWith(duration: dur);
            audioHandler?.updateMedia(_activeMediaItem!);
          }
          _syncPlaybackState();
          notifyListeners();
        }
      }),
    );
    _mkSubs.add(
      p.stream.playing.listen((playing) {
        if (!_useMediaKit ||
            _mkPlayer != p ||
            !_hasLoadedSource ||
            _loadedSeq != _playSeq) {
          return;
        }
        final wasPlaying = isPlaying;
        isPlaying = playing;
        if (playing) {
          isLoading = false;
          lastError = null;
          _consecutiveFailures = 0;
        }
        if (isPlaying && !wasPlaying) {
          _lastHeartbeatAt = DateTime.now();
        } else if (!isPlaying && wasPlaying) {
          _flushHeartbeat();
          unawaited(persistState());
        }
        _syncPlaybackState();
        notifyListeners();
      }),
    );
    _mkSubs.add(
      p.stream.buffering.listen((buf) {
        if (!_useMediaKit ||
            _mkPlayer != p ||
            !_hasLoadedSource ||
            _loadedSeq != _playSeq) {
          return;
        }
        isLoading = buf;
        _syncPlaybackState();
        notifyListeners();
      }),
    );
    _mkSubs.add(
      p.stream.completed.listen((done) {
        final prevDone = _lastMkCompleted;
        _lastMkCompleted = done;
        if (!_useMediaKit ||
            _mkPlayer != p ||
            !_hasLoadedSource ||
            _loadedSeq != _playSeq) {
          return;
        }
        if (!done || prevDone || _handlingCompletion) return;
        _handlingCompletion = true;
        _flushHeartbeat();
        if (sleepEndOfTrack) {
          sleepEndOfTrack = false;
          unawaited(_mkPlayer?.pause());
          notifyListeners();
        } else {
          unawaited(next());
        }
      }),
    );
    _mkSubs.add(
      p.stream.error.listen((err) {
        if (!_useMediaKit || _mkPlayer != p || err.isEmpty || isPlaying) return;
        unawaited(_handleMediaKitError(err, _playSeq));
      }),
    );
    _mkPlayer = p;
    return p;
  }

  Future<void> _handleMediaKitError(String err, int seq) async {
    if (_disposed || seq != _playSeq) return;
    if (await _attemptHandoffRecovery(err, seq)) {
      return;
    }
    if (_disposed || seq != _playSeq) return;
    isLoading = false;
    lastError = err;
    notifyListeners();
  }

  Future<void> _fallbackToMediaKit(
    String url, [
    String? reason,
    int? seq,
    bool autoPlay = true,
    Duration? initialPosition,
  ]) async {
    if (_disposed || (seq != null && seq != _playSeq)) return;
    debugPrint('[AudioController] Falling back to media_kit: $reason ($url)');
    lastError = null;
    fallbackNotice = 'Fallback to media_kit: ${reason ?? "format error"}';
    isLoading = true;
    await _stopAllEngines();
    if (_disposed || (seq != null && seq != _playSeq)) return;
    _useMediaKit = true;
    notifyListeners();
    try {
      final p = _ensureMkPlayer();
      _loadedSeq = seq ?? _playSeq;
      _lastMkCompleted = false;
      _hasLoadedSource = true;
      await p.open(mk.Media(url, httpHeaders: api.authHeaders), play: autoPlay);
      if (seq != null && seq != _playSeq) {
        await p.stop();
        return;
      }
      if (initialPosition != null && initialPosition > Duration.zero) {
        await p.seek(initialPosition);
      }
      await p.setRate(speed);
      _syncPlaybackState();
    } catch (e) {
      isLoading = false;
      final title = (currentTrack?['title'] as String?)?.trim() ?? 'Track';
      if (autoPlay &&
          queue.length > 1 &&
          _consecutiveFailures + 1 < queue.length) {
        _consecutiveFailures++;
        _skippedNoticeCtrl.add('Skipped "$title": track unavailable');
        unawaited(next(fromSkip: true));
      } else {
        lastError = e.toString();
        notifyListeners();
      }
    }
  }

  Future<void> _startCurrent({
    bool autoPlay = true,
    Duration? initialPosition,
    bool resetRecovery = true,
  }) async {
    final track = currentTrack;
    if (track == null) return;
    final seq = ++_playSeq;
    if (resetRecovery) {
      _handoffRecoveryCount = 0;
    }
    _handlingCompletion = false;
    _completedCurrentPlay = false;
    activeLyricIndex = -1;
    lyrics = [];
    lastError = null;
    isLoading = true;
    isPlaying = false;
    _useMediaKit = false;

    await stopExternalVideoIfActive();
    await _stopAllEngines();
    if (seq != _playSeq) return;
    position = initialPosition ?? Duration.zero;
    duration = Duration.zero;
    notifyListeners();

    final tid = (track['id'] as num?)?.toInt();
    final drive = track['drive']?.toString() ?? '';
    final relPath = track['rel_path']?.toString() ?? '';
    final itemTitle = ((track['title'] as String?)?.trim().isNotEmpty == true)
        ? (track['title'] as String).trim()
        : ((track['filename'] as String?)?.trim().isNotEmpty == true
              ? (track['filename'] as String).trim()
              : 'Track');

    final localPath = (tid != null && tid > 0 && offlineMusic != null)
        ? offlineMusic!.localAudioPath(
            tid,
            expectedRelPath: relPath,
            expectedFileHash: track['file_hash']?.toString(),
          )
        : null;
    final isAvailableOffline =
        localPath != null && File(localPath).existsSync();

    if (!isAvailableOffline && track['available'] == false) {
      isLoading = false;
      final reason = track['unavailable_reason'] == 'drive_offline'
          ? 'Drive offline'
          : 'File missing';
      if (autoPlay &&
          queue.length > 1 &&
          _consecutiveFailures + 1 < queue.length) {
        _consecutiveFailures++;
        _skippedNoticeCtrl.add('Skipped "$itemTitle": $reason');
        unawaited(next(fromSkip: true));
      } else {
        lastError = 'Unavailable ($reason)';
        _skippedNoticeCtrl.add('Unavailable: "$itemTitle" ($reason)');
        notifyListeners();
      }
      return;
    }

    if (!isAvailableOffline && (drive.isEmpty || relPath.isEmpty)) {
      isLoading = false;
      lastError = 'Missing track path';
      notifyListeners();
      return;
    }

    final cachedStreamFile = (!isAvailableOffline && !_isVideoContainer(relPath))
        ? await _lookupCachedAudioFile(drive, relPath)
        : null;
    final hasLocalFile =
        isAvailableOffline ||
        (cachedStreamFile != null && cachedStreamFile.existsSync());
    final resolvedLocalPath = isAvailableOffline
        ? localPath
        : cachedStreamFile?.path;

    final url = hasLocalFile
        ? Uri.file(resolvedLocalPath!).toString()
        : await api.resolvePlayableStreamUrl(api.streamUrl(drive, relPath));
    if (seq != _playSeq) return;
    _currentStreamUrl = url;
    final durSec = ((track['duration'] as num?) ?? 0).round();
    final itemArtist = ((track['artist'] as String?)?.trim().isNotEmpty == true)
        ? (track['artist'] as String).trim()
        : 'Unknown Artist';
    final itemAlbum = ((track['album'] as String?)?.trim().isNotEmpty == true)
        ? (track['album'] as String).trim()
        : 'Local Cloud';

    Uri? artUri;
    final localCover = (tid != null && tid > 0 && offlineMusic != null)
        ? offlineMusic!.localCoverPath(tid, expectedRelPath: relPath)
        : null;
    if (localCover != null && File(localCover).existsSync()) {
      artUri = Uri.file(localCover);
    } else if (tid != null && tid > 0) {
      final coverUrl = api.musicCoverUrl(tid);
      artUri = Uri.parse(coverUrl);
      if (!kIsWeb) {
        try {
          final srvTag = api.savedServerId.replaceAll(
            RegExp(r'[^a-zA-Z0-9_-]'),
            '',
          );
          final localFile = File(
            '${Directory.systemTemp.path}/nodecloud_cover_${srvTag}_$tid.webp',
          );
          if (await localFile.exists() && await localFile.length() > 0) {
            artUri = Uri.file(localFile.path);
          } else {
            final bytes = await api
                .getAuthenticatedBytes(coverUrl)
                .timeout(const Duration(seconds: 3), onTimeout: () => null);
            if (seq != _playSeq) return;
            if (bytes != null && bytes.isNotEmpty) {
              await localFile.writeAsBytes(bytes);
              artUri = Uri.file(localFile.path);
            }
          }
        } catch (_) {}
      }
    }
    if (seq != _playSeq) return;

    final item = MediaItem(
      id: _trackIdentityKey(track),
      title: itemTitle,
      artist: itemArtist,
      album: itemAlbum,
      duration: durSec > 0 ? Duration(seconds: durSec) : null,
      artUri: artUri,
    );
    _activeMediaItem = item;
    audioHandler?.updateMedia(item);
    _syncPlaybackState();
    _crossfadeTimer?.cancel();
    _crossfading = false;
    _gaplessNextIndex = null;
    await _applyTrackNormalization(track);
    if (seq != _playSeq) return;

    try {
      final source = hasLocalFile
          ? AudioSource.file(resolvedLocalPath!, tag: item)
          : AudioSource.uri(
              Uri.parse(url),
              headers: api.authHeaders,
              tag: item,
            );

      final sources = <AudioSource>[source];
      if (crossfadeSeconds == 0 &&
          !shuffle &&
          repeatMode != RepeatState.one &&
          !_isVideoContainer(relPath)) {
        final nextIdx = _peekNextIndex();
        if (nextIdx != null) {
          final nextSrc = await _buildAudioSourceForTrack(queue[nextIdx]);
          if (seq != _playSeq) return;
          if (nextSrc != null) {
            sources.add(nextSrc);
            _gaplessNextIndex = nextIdx;
          }
        }
      }

      _loadedSeq = seq;
      _lastJustAudioState = null;
      _hasLoadedSource = true;
      await player.setAudioSources(
        sources,
        initialIndex: 0,
        initialPosition: initialPosition ?? Duration.zero,
      );
      if (seq != _playSeq) {
        await player.stop();
        return;
      }
      await player.setVolume(1.0);
      if (seq != _playSeq) {
        await player.stop();
        return;
      }
      await player.setSpeed(speed);
      if (seq != _playSeq) {
        await player.stop();
        return;
      }
      if (autoPlay) {
        unawaited(player.play());
      } else {
        isLoading = false;
        isPlaying = false;
        notifyListeners();
      }
      unawaited(persistState(syncRemote: autoPlay));
      unawaited(_prefetchNextTrack(seq));
    } catch (e) {
      if (isAvailableOffline) {
        isLoading = false;
        lastError = e.toString();
        notifyListeners();
      } else if (await _attemptHandoffRecovery(e.toString(), seq)) {
        return;
      } else {
        await _fallbackToMediaKit(
          url,
          e.toString(),
          seq,
          autoPlay,
          initialPosition,
        );
      }
    }

    if (seq != _playSeq) return;
    if (!isAvailableOffline && tid != null && tid > 0) {
      await _loadLyricsForTrack(tid, seq);
    }
  }

  Future<void> play() async {
    if (currentTrack == null) return;
    await stopExternalVideoIfActive();
    if (_useMediaKit && _mkPlayer != null) {
      if (!_mkPlayer!.state.playing) {
        await _mkPlayer!.play();
        isPlaying = true;
        _syncPlaybackState();
        notifyListeners();
      }
      return;
    }
    if (player.processingState == ProcessingState.idle) {
      await _startCurrent(autoPlay: true, initialPosition: position);
      return;
    }
    if (player.processingState == ProcessingState.completed) {
      _handlingCompletion = false;
      await player.seek(Duration.zero);
    }
    unawaited(player.play());
    isPlaying = true;
    _syncPlaybackState(justAudioState: player.processingState);
    notifyListeners();
  }

  Future<void> pause() async {
    if (currentTrack == null) return;
    if (_useMediaKit && _mkPlayer != null) {
      await _mkPlayer!.pause();
      isPlaying = false;
      _syncPlaybackState();
      notifyListeners();
      return;
    }
    unawaited(player.pause());
    isPlaying = false;
    _syncPlaybackState(justAudioState: player.processingState);
    notifyListeners();
  }

  Future<void> togglePlay() async {
    if (currentTrack == null) return;
    if (_useMediaKit && _mkPlayer != null) {
      final currentlyPlaying = _mkPlayer!.state.playing;
      if (currentlyPlaying) {
        await pause();
      } else {
        await play();
      }
      return;
    }
    if (player.processingState == ProcessingState.idle) {
      await _startCurrent(autoPlay: true, initialPosition: position);
      return;
    }
    if (isPlaying || player.playing) {
      await pause();
    } else {
      await play();
    }
  }

  Future<void> previous() async {
    if (queue.isEmpty) return;
    await stopExternalVideoIfActive();
    _flushHeartbeat();
    currentIndex = currentIndex <= 0 ? queue.length - 1 : currentIndex - 1;
    await _startCurrent();
  }

  Future<void> next({bool fromSkip = false}) async {
    if (queue.isEmpty) return;
    await stopExternalVideoIfActive();
    _flushHeartbeat();
    if (!fromSkip && repeatMode == RepeatState.one) {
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
      if (!fromSkip &&
          currentIndex >= queue.length - 1 &&
          repeatMode == RepeatState.off) {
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
    unawaited(_invalidateGaplessNext());
    notifyListeners();
  }

  void cycleRepeat() {
    const vals = RepeatState.values;
    repeatMode = vals[(vals.indexOf(repeatMode) + 1) % vals.length];
    unawaited(_invalidateGaplessNext());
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
    final seq = ++_playSeq;
    _flushHeartbeat();
    _completedCurrentPlay =
        true; // don't send music heartbeat for audiobook streams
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
      },
    ];
    currentIndex = 0;

    await stopExternalVideoIfActive();
    await _stopAllEngines();
    if (seq != _playSeq) return;
    position = Duration.zero;
    duration = Duration.zero;
    notifyListeners();

    final item = MediaItem(
      id: id,
      title: title,
      artist: artist,
      album: album,
      duration: (durationSeconds ?? 0) > 0
          ? Duration(seconds: durationSeconds!)
          : null,
    );
    _activeMediaItem = item;
    audioHandler?.updateMedia(item);
    _syncPlaybackState();

    try {
      _loadedSeq = seq;
      _lastJustAudioState = null;
      _hasLoadedSource = true;
      await player.setAudioSource(
        AudioSource.uri(Uri.parse(url), headers: api.authHeaders, tag: item),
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

  void playNext(Map<String, dynamic> track) {
    final copy = _sanitizeTrackForQueue(track);
    if (queue.isEmpty) {
      unawaited(playFromQueue(copy, [copy]));
      return;
    }
    final insertAt = (currentIndex + 1).clamp(0, queue.length);
    queue.insert(insertAt, copy);
    unawaited(_invalidateGaplessNext());
    notifyListeners();
    unawaited(persistState(syncRemote: false));
  }

  void addToQueue(Map<String, dynamic> track) {
    final copy = _sanitizeTrackForQueue(track);
    if (queue.isEmpty) {
      unawaited(playFromQueue(copy, [copy]));
      return;
    }
    queue.add(copy);
    notifyListeners();
    unawaited(persistState(syncRemote: false));
  }

  void reorderQueue(int oldIndex, int newIndex) {
    if (oldIndex < 0 || oldIndex >= queue.length) return;
    if (newIndex > oldIndex) newIndex--;
    if (newIndex < 0 || newIndex >= queue.length || oldIndex == newIndex) {
      return;
    }
    final item = queue.removeAt(oldIndex);
    queue.insert(newIndex, item);
    if (currentIndex == oldIndex) {
      currentIndex = newIndex;
    } else if (oldIndex < currentIndex && newIndex >= currentIndex) {
      currentIndex--;
    } else if (oldIndex > currentIndex && newIndex <= currentIndex) {
      currentIndex++;
    }
    unawaited(_invalidateGaplessNext());
    notifyListeners();
    unawaited(persistState(syncRemote: false));
  }

  void removeFromQueueAt(int idx) {
    if (idx < 0 || idx >= queue.length) return;
    if (idx == currentIndex) {
      if (queue.length == 1) {
        unawaited(stopAndClose());
        return;
      }
      queue.removeAt(idx);
      if (currentIndex >= queue.length) currentIndex = 0;
      unawaited(_startCurrent());
      return;
    }
    removeFromQueue(idx);
  }

  void moveNextInQueue(int idx) {
    if (idx == currentIndex || idx < 0 || idx >= queue.length) return;
    final item = queue.removeAt(idx);
    final insertAt = idx < currentIndex ? currentIndex : currentIndex + 1;
    queue.insert(insertAt, item);
    if (idx < currentIndex) currentIndex--;
    unawaited(_invalidateGaplessNext());
    notifyListeners();
    unawaited(persistState(syncRemote: false));
  }

  void removeFromQueue(int idx) {
    if (idx == currentIndex || idx < 0 || idx >= queue.length) return;
    queue.removeAt(idx);
    if (idx < currentIndex) currentIndex--;
    unawaited(_invalidateGaplessNext());
    notifyListeners();
    unawaited(persistState(syncRemote: false));
  }

  void setSleepTimerMinutes(int minutes) {
    cancelSleepTimer(notify: false);
    if (minutes <= 0) {
      notifyListeners();
      return;
    }
    sleepEndOfTrack = false;
    sleepRemaining = Duration(minutes: minutes);
    _sleepTimer = Timer.periodic(const Duration(seconds: 1), (t) {
      final rem = sleepRemaining;
      if (rem == null) {
        t.cancel();
        return;
      }
      final nextRem = rem - const Duration(seconds: 1);
      if (nextRem <= Duration.zero) {
        t.cancel();
        sleepRemaining = null;
        if (isPlaying) {
          if (_useMediaKit) {
            unawaited(_mkPlayer?.pause());
          } else {
            unawaited(player.pause());
          }
        }
        unawaited(_setPlayerVolume(1.0));
        notifyListeners();
      } else {
        sleepRemaining = nextRem;
        if (nextRem.inSeconds <= 4) {
          final vol = (nextRem.inSeconds / 4.0).clamp(0.05, 1.0);
          unawaited(_setPlayerVolume(vol));
        }
        notifyListeners();
      }
    });
    notifyListeners();
  }

  void setSleepEndOfTrack() {
    cancelSleepTimer(notify: false);
    sleepEndOfTrack = true;
    notifyListeners();
  }

  void cancelSleepTimer({bool notify = true}) {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    sleepRemaining = null;
    sleepEndOfTrack = false;
    unawaited(_setPlayerVolume(1.0));
    if (notify) notifyListeners();
  }

  Future<void> _setPlayerVolume(double vol) async {
    try {
      if (_useMediaKit) {
        await _mkPlayer?.setVolume(vol * 100.0);
      } else {
        await player.setVolume(vol);
      }
    } catch (_) {}
  }

  Future<void> persistState({bool syncRemote = true}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (queue.isEmpty || currentIndex < 0) {
        await prefs.remove(_statePrefKey);
      } else {
        final cleanQueue = queue.map(_sanitizeTrackForQueue).toList();
        final payload = jsonEncode({
          'queue': cleanQueue,
          'currentIndex': currentIndex,
          'positionMs': position.inMilliseconds,
          'shuffle': shuffle,
          'repeatMode': repeatMode.index,
          'speed': speed,
        });
        await prefs.setString(_statePrefKey, payload);
      }
    } catch (_) {}

    if (syncRemote && currentTrack != null) {
      final tid = (currentTrack!['id'] as num?)?.toInt();
      if (tid != null && tid > 0) {
        final qIds = queue
            .map((e) => (e['id'] as num?)?.toInt() ?? 0)
            .where((id) => id > 0)
            .toList();
        await api.savePlaybackState(
          trackId: tid,
          queueTrackIds: qIds,
          currentIndex: currentIndex,
          positionMs: position.inMilliseconds,
          isPlaying: isPlaying,
        );
      }
    }
  }

  Future<void> restorePersistedState() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_statePrefKey);
      if (raw == null || raw.isEmpty) return;
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final savedQueue = (data['queue'] as List<dynamic>? ?? [])
          .map(
            (e) => _sanitizeTrackForQueue(Map<String, dynamic>.from(e as Map)),
          )
          .toList();
      final idx = (data['currentIndex'] as num?)?.toInt() ?? -1;
      if (savedQueue.isEmpty || idx < 0 || idx >= savedQueue.length) return;
      queue = savedQueue;
      currentIndex = idx;
      shuffle = data['shuffle'] == true;
      final repIdx = (data['repeatMode'] as num?)?.toInt() ?? 0;
      repeatMode =
          RepeatState.values[repIdx.clamp(0, RepeatState.values.length - 1)];
      speed = ((data['speed'] as num?) ?? 1.0).toDouble();
      final posMs = (data['positionMs'] as num?)?.toInt() ?? 0;
      await _startCurrent(
        autoPlay: false,
        initialPosition: posMs > 0 ? Duration(milliseconds: posMs) : null,
      );
    } catch (_) {}
  }

  Future<void> stopAndClose() async {
    ++_playSeq;
    _flushHeartbeat();
    _useMediaKit = false;
    _currentStreamUrl = null;
    _activeMediaItem = null;
    await _stopAllEngines();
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
    await persistState(syncRemote: false);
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
      final curMs = pos.inMilliseconds + lyricsOffsetMs;
      int idx = -1;
      for (int i = 0; i < lyrics.length; i++) {
        final lineMs =
            (lyrics[i]['time_ms'] as num?)?.toInt() ??
            (((lyrics[i]['time'] as num?) ?? 0) * 1000).round();
        if (curMs >= lineMs) {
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

  Future<void> _loadLyricsForTrack(int tid, int seq) async {
    try {
      final data = await api.getLyricsData(tid);
      if (seq != _playSeq) return;
      final rawLines = (data['lines'] as List<dynamic>?) ?? [];
      lyrics = rawLines
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      hasSyncedLyrics = data['has_synced'] == true;
      lyricsOffsetMs = (data['offset_ms'] as num?)?.toInt() ?? 0;
      activeLyricIndex = -1;
      _updateLyricAndCompletion(position);
      notifyListeners();
    } catch (_) {}
  }

  Future<void> adjustLyricsOffset(int deltaMs) async {
    final track = currentTrack;
    final tid = (track?['id'] as num?)?.toInt();
    lyricsOffsetMs = (lyricsOffsetMs + deltaMs).clamp(-10000, 10000);
    _updateLyricAndCompletion(position);
    notifyListeners();
    if (tid != null && tid > 0) {
      try {
        await api.setLyricsOffset(tid, lyricsOffsetMs);
      } catch (_) {}
    }
  }

  Future<void> resetLyricsOffset() async {
    final track = currentTrack;
    final tid = (track?['id'] as num?)?.toInt();
    lyricsOffsetMs = 0;
    _updateLyricAndCompletion(position);
    notifyListeners();
    if (tid != null && tid > 0) {
      try {
        await api.setLyricsOffset(tid, 0);
      } catch (_) {}
    }
  }

  int? _peekNextIndex() {
    if (queue.isEmpty) return null;
    if (shuffle && queue.length > 1) return null;
    if (currentIndex >= queue.length - 1) {
      return repeatMode == RepeatState.all ? 0 : null;
    }
    return currentIndex + 1;
  }

  Future<MediaItem> _mediaItemForTrack(Map<String, dynamic> track) async {
    final relPath = track['rel_path']?.toString() ?? '';
    final tid = (track['id'] as num?)?.toInt();
    final durSec = ((track['duration'] as num?) ?? 0).round();
    final itemTitle = ((track['title'] as String?)?.trim().isNotEmpty == true)
        ? (track['title'] as String).trim()
        : ((track['filename'] as String?)?.trim().isNotEmpty == true
              ? (track['filename'] as String).trim()
              : 'Track');
    final itemArtist = ((track['artist'] as String?)?.trim().isNotEmpty == true)
        ? (track['artist'] as String).trim()
        : 'Unknown Artist';
    final itemAlbum = ((track['album'] as String?)?.trim().isNotEmpty == true)
        ? (track['album'] as String).trim()
        : 'Local Cloud';
    Uri? artUri;
    final localCover = (tid != null && tid > 0 && offlineMusic != null)
        ? offlineMusic!.localCoverPath(tid, expectedRelPath: relPath)
        : null;
    if (localCover != null && File(localCover).existsSync()) {
      artUri = Uri.file(localCover);
    } else if (tid != null && tid > 0) {
      final coverUrl = api.musicCoverUrl(tid);
      if (kIsWeb || debugPlayerFactory != null) {
        artUri = Uri.parse(coverUrl);
      } else {
        final cacheKey = AuthNetworkImage.cacheKeyForUrl(
          coverUrl,
          serverId: api.savedServerId,
        );
        try {
          final cachedFile = await api.pinnedCacheManager
              .getSingleFile(coverUrl, key: cacheKey)
              .timeout(const Duration(seconds: 3));
          if (await cachedFile.exists() && await cachedFile.length() > 0) {
            artUri = Uri.file(cachedFile.path);
          }
        } catch (_) {}
        if (artUri == null) {
          try {
            final signed = await api.signMediaUrl(
              '/api/music/cover/$tid',
              ttlSeconds: 1800,
            );
            artUri = Uri.parse(signed);
          } catch (_) {
            artUri = Uri.parse(coverUrl);
          }
        }
      }
    }
    return MediaItem(
      id: _trackIdentityKey(track),
      title: itemTitle,
      artist: itemArtist,
      album: itemAlbum,
      duration: durSec > 0 ? Duration(seconds: durSec) : null,
      artUri: artUri,
    );
  }

  String _cacheKeyForTrack(String drive, String relPath) {
    final streamUri = Uri.parse(api.streamUrl(drive, relPath));
    final qualityTag = streamUri.queryParameters['quality'] ?? 'original';
    return AudioStreamCache.buildKey(
      serverId: api.savedServerId,
      drive: drive,
      relPath: relPath,
      qualityTag: qualityTag,
    );
  }

  Future<File?> _lookupCachedAudioFile(String drive, String relPath) async {
    if (kIsWeb || drive.isEmpty || relPath.isEmpty) return null;
    if (debugPlayerFactory != null && streamCache.cacheDirOverride == null) {
      return null;
    }
    try {
      return await streamCache.getCachedFile(_cacheKeyForTrack(drive, relPath));
    } catch (_) {
      return null;
    }
  }

  Future<void> _prefetchNextTrack(int seq) async {
    if (kIsWeb || _disposed || seq != _playSeq) return;
    if (debugPlayerFactory != null && streamCache.cacheDirOverride == null) {
      return;
    }
    final nextIdx = _peekNextIndex();
    if (nextIdx == null || nextIdx < 0 || nextIdx >= queue.length) return;
    final track = queue[nextIdx];
    final tid = (track['id'] as num?)?.toInt();
    final drive = track['drive']?.toString() ?? '';
    final relPath = track['rel_path']?.toString() ?? '';
    if (drive.isEmpty || relPath.isEmpty || _isVideoContainer(relPath)) return;
    if (track['available'] == false) return;
    if (tid != null && tid > 0 && offlineMusic != null) {
      final offPath = offlineMusic!.localAudioPath(
        tid,
        expectedRelPath: relPath,
        expectedFileHash: track['file_hash']?.toString(),
      );
      if (offPath != null && File(offPath).existsSync()) return;
    }
    final key = _cacheKeyForTrack(drive, relPath);
    final rawUri = Uri.parse(api.streamUrl(drive, relPath));
    await streamCache.downloadAndCache(
      key,
      rawUri,
      client: api.mediaHttpClient,
      headers: api.authHeaders,
      signedHeadersProvider: (m, u) => api.buildSignedHeaders(m, u),
      isCancelled: () => _disposed || seq != _playSeq,
    );
  }

  Future<AudioSource?> _buildAudioSourceForTrack(
    Map<String, dynamic> track,
  ) async {
    final tid = (track['id'] as num?)?.toInt();
    final drive = track['drive']?.toString() ?? '';
    final relPath = track['rel_path']?.toString() ?? '';
    final localPath = (tid != null && tid > 0 && offlineMusic != null)
        ? offlineMusic!.localAudioPath(
            tid,
            expectedRelPath: relPath,
            expectedFileHash: track['file_hash']?.toString(),
          )
        : null;
    final isOffline = localPath != null && File(localPath).existsSync();
    if (!isOffline && track['available'] == false) return null;
    if (!isOffline && (drive.isEmpty || relPath.isEmpty)) return null;
    final item = await _mediaItemForTrack(track);
    if (isOffline) {
      return AudioSource.file(localPath, tag: item);
    }
    if (!_isVideoContainer(relPath)) {
      final cachedFile = await _lookupCachedAudioFile(drive, relPath);
      if (cachedFile != null && cachedFile.existsSync()) {
        return AudioSource.file(cachedFile.path, tag: item);
      }
    }
    final url = await api.resolvePlayableStreamUrl(
      api.streamUrl(drive, relPath),
    );
    return AudioSource.uri(Uri.parse(url), headers: api.authHeaders, tag: item);
  }

  Future<void> _handleGaplessAdvance() async {
    final seq = _playSeq;
    final nextIdx = _gaplessNextIndex;
    if (nextIdx == null || nextIdx < 0 || nextIdx >= queue.length) return;
    final expectedTrack = queue[nextIdx];
    final expectedId = _trackIdentityKey(expectedTrack);
    final curTrack = currentTrack;
    final curId = curTrack != null ? _trackIdentityKey(curTrack) : '';
    final activeTag = player.sequenceState.currentSource?.tag;
    if (activeTag is! MediaItem ||
        activeTag.id != expectedId ||
        activeTag.id == curId) {
      return;
    }

    _gaplessNextIndex = null;
    _flushHeartbeat();
    currentIndex = nextIdx;
    _completedCurrentPlay = false;
    activeLyricIndex = -1;
    lyrics = [];
    hasSyncedLyrics = false;
    lyricsOffsetMs = 0;

    final track = currentTrack;
    if (track != null) {
      final item = await _mediaItemForTrack(track);
      if (seq != _playSeq) return;
      _activeMediaItem = item;
      audioHandler?.updateMedia(item);
      await _applyTrackNormalization(track);
      if (seq != _playSeq) return;
      final tid = (track['id'] as num?)?.toInt();
      if (tid != null && tid > 0) {
        unawaited(_loadLyricsForTrack(tid, _playSeq));
      }
      final followingIdx = _peekNextIndex();
      if (followingIdx != null &&
          !_isVideoContainer(track['rel_path']?.toString() ?? '')) {
        final followingSrc = await _buildAudioSourceForTrack(
          queue[followingIdx],
        );
        if (seq != _playSeq) return;
        if (followingSrc != null) {
          try {
            await player.addAudioSource(followingSrc);
            _gaplessNextIndex = followingIdx;
          } catch (_) {}
        }
      }
    }
    unawaited(persistState());
    notifyListeners();
  }

  Future<void> _beginCrossfade(int nextIdx) async {
    if (_crossfading || nextIdx < 0 || nextIdx >= queue.length) return;
    _crossfading = true;
    final seq = _playSeq;
    final nextTrack = queue[nextIdx];
    final nextSrc = await _buildAudioSourceForTrack(nextTrack);
    if (nextSrc == null || seq != _playSeq) {
      _crossfading = false;
      return;
    }

    _deckB ??= _createAudioPlayer(attachEffects: false);
    final outgoing = player;
    final incoming = _deckB!;
    try {
      await incoming.setAudioSource(nextSrc);
      if (seq != _playSeq) {
        await incoming.stop();
        _crossfading = false;
        return;
      }
      await incoming.setSpeed(speed);
      await incoming.setVolume(0.0);
      unawaited(incoming.play());
    } catch (_) {
      _crossfading = false;
      return;
    }

    final totalSteps = (crossfadeSeconds * 10).clamp(10, 80);
    int step = 0;
    _crossfadeTimer?.cancel();
    _crossfadeTimer = Timer.periodic(const Duration(milliseconds: 100), (
      t,
    ) async {
      step++;
      final frac = (step / totalSteps).clamp(0.0, 1.0);
      try {
        await outgoing.setVolume(1.0 - frac);
        await incoming.setVolume(frac);
      } catch (_) {}

      if (step >= totalSteps || seq != _playSeq) {
        t.cancel();
        try {
          await outgoing.stop();
          await outgoing.setVolume(1.0);
        } catch (_) {}
        if (seq == _playSeq) {
          _flushHeartbeat();
          player = incoming;
          _deckB = outgoing;
          _loadedSeq = seq;
          _lastJustAudioState = null;
          _hasLoadedSource = true;
          _attachPlayerListeners(player);
          currentIndex = nextIdx;
          _completedCurrentPlay = false;
          activeLyricIndex = -1;
          lyrics = [];
          hasSyncedLyrics = false;
          lyricsOffsetMs = 0;
          final item = await _mediaItemForTrack(nextTrack);
          _activeMediaItem = item;
          audioHandler?.updateMedia(item);
          _syncPlaybackState();
          await _applyTrackNormalization(nextTrack);
          final tid = (nextTrack['id'] as num?)?.toInt();
          if (tid != null && tid > 0) {
            unawaited(_loadLyricsForTrack(tid, seq));
          }
          unawaited(persistState());
          notifyListeners();
        }
        _crossfading = false;
      }
    });
  }

  Future<void> _loadAudioPreferences() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      crossfadeSeconds = prefs.getInt(_prefCrossfade) ?? 0;
      eqEnabled = prefs.getBool(_prefEqEnabled) ?? false;
      eqPreset = prefs.getString(_prefEqPreset) ?? 'Flat';
      volumeNormalization = prefs.getBool(_prefVolNorm) ?? false;
      final savedBands = prefs.getString(_prefEqBands);
      if (savedBands != null && savedBands.isNotEmpty) {
        eqBandGains = (jsonDecode(savedBands) as List<dynamic>)
            .map((e) => (e as num).toDouble())
            .toList();
      }
      if (hasAndroidAudioEffects) {
        await _androidEq!.setEnabled(eqEnabled);
        final params = await _androidEq!.parameters;
        eqMinDb = params.minDecibels;
        eqMaxDb = params.maxDecibels;
        eqBandLabels = params.bands.map((b) {
          final hz = b.centerFrequency.round();
          return hz >= 1000
              ? '${(hz / 1000).toStringAsFixed(1)}kHz'
              : '${hz}Hz';
        }).toList();
        if (eqBandGains.length != params.bands.length) {
          eqBandGains = params.bands.map((b) => b.gain).toList();
        } else {
          for (int i = 0; i < params.bands.length; i++) {
            await params.bands[i].setGain(
              eqBandGains[i].clamp(eqMinDb, eqMaxDb),
            );
          }
        }
        await _androidLoudness!.setEnabled(volumeNormalization);
      }
      notifyListeners();
    } catch (_) {}
  }

  Future<void> setCrossfadeSeconds(int sec) async {
    crossfadeSeconds = sec.clamp(0, 8);
    if (crossfadeSeconds > 0) {
      await _invalidateGaplessNext();
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_prefCrossfade, crossfadeSeconds);
    } catch (_) {}
    notifyListeners();
  }

  Future<void> setEqEnabled(bool enabled) async {
    eqEnabled = enabled;
    try {
      if (hasAndroidAudioEffects) {
        await _androidEq!.setEnabled(enabled);
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefEqEnabled, enabled);
    } catch (_) {}
    notifyListeners();
  }

  Future<void> applyEqPreset(String presetName) async {
    eqPreset = presetName;
    final values = eqPresets[presetName];
    if (values != null && eqBandGains.isNotEmpty) {
      for (int i = 0; i < eqBandGains.length; i++) {
        final v = values[i % values.length].clamp(eqMinDb, eqMaxDb);
        eqBandGains[i] = v;
      }
      await _pushEqBandsToAndroid();
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefEqPreset, eqPreset);
      await prefs.setString(_prefEqBands, jsonEncode(eqBandGains));
    } catch (_) {}
    notifyListeners();
  }

  Future<void> setEqBandGain(int index, double gainDb) async {
    if (index < 0 || index >= eqBandGains.length) return;
    eqPreset = 'Custom';
    eqBandGains[index] = gainDb.clamp(eqMinDb, eqMaxDb);
    await _pushEqBandsToAndroid();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefEqPreset, eqPreset);
      await prefs.setString(_prefEqBands, jsonEncode(eqBandGains));
    } catch (_) {}
    notifyListeners();
  }

  Future<void> _pushEqBandsToAndroid() async {
    if (!hasAndroidAudioEffects) return;
    try {
      final params = await _androidEq!.parameters;
      for (int i = 0; i < params.bands.length && i < eqBandGains.length; i++) {
        await params.bands[i].setGain(eqBandGains[i].clamp(eqMinDb, eqMaxDb));
      }
    } catch (_) {}
  }

  Future<void> setVolumeNormalization(bool enabled) async {
    volumeNormalization = enabled;
    try {
      if (hasAndroidAudioEffects) {
        await _androidLoudness!.setEnabled(enabled);
      }
      await _applyTrackNormalization(currentTrack);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefVolNorm, enabled);
    } catch (_) {}
    notifyListeners();
  }

  Future<void> _applyTrackNormalization(Map<String, dynamic>? track) async {
    if (!hasAndroidAudioEffects) return;
    try {
      if (!volumeNormalization) {
        await _androidLoudness!.setEnabled(false);
        return;
      }
      await _androidLoudness!.setEnabled(true);
      final rg = (track?['replay_gain_db'] as num?)?.toDouble() ?? 0.0;
      final clampedGain = rg.clamp(-12.0, 6.0);
      await _androidLoudness!.setTargetGain(clampedGain);
    } catch (_) {}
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
    _disposed = true;
    ++_playSeq;
    _heartbeatTimer?.cancel();
    _bufferingWatchdog?.cancel();
    _sleepTimer?.cancel();
    _crossfadeTimer?.cancel();
    _cancelPlayerSubs();
    _cancelMkSubs();
    _skippedNoticeCtrl.close();
    player.dispose();
    _deckB?.dispose();
    _mkPlayer?.dispose();
    super.dispose();
  }
}
