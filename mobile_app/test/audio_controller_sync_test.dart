import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:local_cloud_app/services/api_client.dart';
import 'package:local_cloud_app/services/audio_controller.dart';
import 'package:local_cloud_app/services/audio_stream_cache.dart';
import 'package:local_cloud_app/services/offline_music_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SyncFakePlayer implements AudioPlayer {
  final StreamController<Duration> _posCtrl = StreamController<Duration>.broadcast();
  final StreamController<Duration?> _durCtrl = StreamController<Duration?>.broadcast();
  final StreamController<int?> _idxCtrl = StreamController<int?>.broadcast();
  final StreamController<PlayerState> _stateCtrl = StreamController<PlayerState>.broadcast();
  final StreamController<PlaybackEvent> _eventCtrl = StreamController<PlaybackEvent>.broadcast();
  final StreamController<SequenceState> _seqStateCtrl = StreamController<SequenceState>.broadcast();

  ProcessingState _processingState = ProcessingState.idle;
  bool _playing = false;
  int stopCalls = 0;
  int removeRangeCalls = 0;
  List<AudioSource> lastSources = const [];
  bool failOnSetAudioSources = false;

  @override
  Stream<Duration> get positionStream => _posCtrl.stream;
  @override
  Stream<Duration?> get durationStream => _durCtrl.stream;
  @override
  Stream<int?> get currentIndexStream => _idxCtrl.stream;
  @override
  Stream<PlayerState> get playerStateStream => _stateCtrl.stream;
  @override
  Stream<PlaybackEvent> get playbackEventStream => _eventCtrl.stream;
  @override
  Stream<SequenceState> get sequenceStateStream => _seqStateCtrl.stream;
  @override
  ProcessingState get processingState => _processingState;
  @override
  bool get playing => _playing;
  @override
  List<AudioSource> get audioSources => lastSources;

  @override
  Future<void> removeAudioSourceRange(int start, int end) async {
    removeRangeCalls++;
    if (start >= 0 && end <= lastSources.length && start < end) {
      lastSources = [...lastSources]..removeRange(start, end);
    }
  }

  @override
  Future<void> play() async {
    _playing = true;
    _processingState = ProcessingState.ready;
    _stateCtrl.add(PlayerState(true, ProcessingState.ready));
  }

  @override
  Future<void> pause() async {
    _playing = false;
    _stateCtrl.add(PlayerState(false, _processingState));
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    _playing = false;
    _processingState = ProcessingState.idle;
    _stateCtrl.add(PlayerState(false, ProcessingState.idle));
  }

  @override
  Future<void> seek(Duration? position, {int? index}) async {}

  @override
  Future<Duration?> setAudioSources(
    List<AudioSource> children, {
    bool preload = true,
    int? initialIndex,
    Duration? initialPosition,
    ShuffleOrder? shuffleOrder,
  }) async {
    lastSources = List<AudioSource>.from(children);
    if (failOnSetAudioSources) {
      throw Exception('Simulated ExoPlayer source error');
    }
    _processingState = ProcessingState.ready;
    _stateCtrl.add(PlayerState(_playing, ProcessingState.ready));
    _durCtrl.add(const Duration(seconds: 207));
    return const Duration(seconds: 207);
  }

  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> setSpeed(double speed) async {}

  @override
  Future<void> dispose() async {
    await _posCtrl.close();
    await _durCtrl.close();
    await _idxCtrl.close();
    await _stateCtrl.close();
    await _eventCtrl.close();
    await _seqStateCtrl.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _SlowApiClient extends CloudApiClient {
  int delayMs = 0;
  _SlowApiClient() : super(baseUrl: 'http://127.0.0.1:8000');

  @override
  Future<String> resolvePlayableStreamUrl(String rawUrl) async {
    if (delayMs > 0) {
      await Future<void>.delayed(Duration(milliseconds: delayMs));
    }
    return rawUrl;
  }

  @override
  Future<void> savePlaybackState({
    int? trackId,
    required List<int> queueTrackIds,
    required int currentIndex,
    required int positionMs,
    required bool isPlaying,
    String? deviceName,
  }) async {}

  @override
  Future<void> sendHeartbeat(int trackId, int deltaSeconds, bool completed) async {}

  @override
  Future<Map<String, dynamic>> getLyricsData(int trackId) async => {'lines': [], 'has_synced': false};
}

List<Map<String, dynamic>> _mp4AndMp3Queue() => [
      {
        'id': 2105,
        'drive': 'HDD_2',
        'rel_path': 'Music/Darwinn/109 - Stitches.mp4',
        'title': 'Stitches',
        'artist': 'Shawn Mendes',
        'album': 'Handwritten',
        'duration': 207,
      },
      {
        'id': 2104,
        'drive': 'HDD_2',
        'rel_path': 'Music/Darwinn/108 - this is what autumn feels like.mp4',
        'title': 'this is what autumn feels like',
        'artist': 'JVKE',
        'album': 'Single',
        'duration': 170,
      },
      {
        'id': 2106,
        'drive': 'SSD_A',
        'rel_path': 'Music/AudioTrack.mp3',
        'title': 'AudioTrack',
        'artist': 'Artist',
        'album': 'Album',
        'duration': 180,
      },
    ];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('video-container track never pre-buffers nextSource and error stops player cleanly', () async {
    final fake = _SyncFakePlayer();
    fake.failOnSetAudioSources = true;
    final controller = AudioController(
      _SlowApiClient(),
      debugPlayerFactory: ({bool attachEffects = false}) => fake,
      loadPreferences: false,
    );

    final q = _mp4AndMp3Queue();
    await controller.playFromQueue(q[0], q);
    await Future<void>.delayed(Duration.zero);

    // 109 - Stitches.mp4 must have ONLY 1 source (never pre-buffering 108 - autumn.mp4)
    expect(fake.lastSources.length, 1);
    expect(controller.debugGaplessNextIndex, isNull);
    // Falling back to media_kit stopped just_audio cleanly before attempting mkPlayer
    expect(fake.stopCalls, greaterThanOrEqualTo(2));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    controller.dispose();
  });

  test('queue mutations invalidate stale _gaplessNextIndex pre-buffers', () async {
    final fake = _SyncFakePlayer();
    final controller = AudioController(
      _SlowApiClient(),
      debugPlayerFactory: ({bool attachEffects = false}) => fake,
      loadPreferences: false,
    );

    // Start from an .mp3 track followed by another track so gapless pre-buffer is created
    final mp3Queue = [
      _mp4AndMp3Queue()[2],
      _mp4AndMp3Queue()[0],
      _mp4AndMp3Queue()[1],
    ];
    await controller.playFromQueue(mp3Queue[0], mp3Queue);
    await Future<void>.delayed(Duration.zero);
    expect(controller.debugGaplessNextIndex, 1);
    expect(fake.lastSources.length, 2);

    controller.toggleShuffle();
    await Future<void>.delayed(Duration.zero);
    expect(controller.debugGaplessNextIndex, isNull);
    expect(fake.removeRangeCalls, greaterThanOrEqualTo(1));

    // Re-arm and test playNext & reorderQueue invalidation
    controller.toggleShuffle();
    await controller.playAtIndex(0);
    await Future<void>.delayed(Duration.zero);
    expect(controller.debugGaplessNextIndex, 1);
    controller.playNext(mp3Queue[2]);
    await Future<void>.delayed(Duration.zero);
    expect(controller.debugGaplessNextIndex, isNull);

    await controller.playAtIndex(0);
    await Future<void>.delayed(Duration.zero);
    expect(controller.debugGaplessNextIndex, 1);
    controller.reorderQueue(1, 3);
    await Future<void>.delayed(Duration.zero);
    expect(controller.debugGaplessNextIndex, isNull);
    controller.dispose();
  });

  test('stale _playSeq async loads abort without altering active track', () async {
    final api = _SlowApiClient();
    final fake = _SyncFakePlayer();
    final controller = AudioController(
      api,
      debugPlayerFactory: ({bool attachEffects = false}) => fake,
      loadPreferences: false,
    );

    final q = _mp4AndMp3Queue();
    api.delayMs = 50;
    final fSlow = controller.playFromQueue(q[0], q);
    // Immediately switch to track 2 (no delay) before slow track 0 finishes resolving
    api.delayMs = 0;
    await controller.playAtIndex(2);
    await fSlow;
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // Active track must remain index 2 (AudioTrack), never overwritten by slow track 0
    expect(controller.currentIndex, 2);
    expect(controller.currentTrack!['id'], 2106);
    controller.dispose();
  });

  test('OfflineMusicService ignores cached file when rel_path does not match', () async {
    final tempDir = await Directory.systemTemp.createTemp('offline_rel_guard_');
    try {
      final f = File('${tempDir.path}/cached_wrong.mp3')..writeAsBytesSync([1, 2, 3]);
      final manifestFile = File('${tempDir.path}/offline_music_index.json');
      final api = CloudApiClient(baseUrl: 'http://127.0.0.1:8000');
      api.savedServerId = 'srv-X';
      api.profileId = 1;

      await manifestFile.writeAsString(
        '{"srv-X/1/2105":{"track_id":2105,"server_id":"srv-X","profile_id":1,"local_path":"${f.path.replaceAll('\\', '\\\\')}","rel_path":"Music/OtherSong.mp3","size_bytes":3}}',
      );
      final svc = OfflineMusicService(api: api, baseDirOverride: tempDir);
      await svc.init();

      // Same rel_path succeeds, mismatched rel_path returns null (forces clean server stream)
      expect(svc.localAudioPath(2105, expectedRelPath: 'Music/OtherSong.mp3'), f.path);
      expect(svc.localAudioPath(2105, expectedRelPath: 'Music/Darwinn/109 - Stitches.mp4'), isNull);
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test('AudioController uses resilient AndroidLoadControl and AudioStreamCache evicts LRU over cap', () async {
    final loadCfg = AudioController.defaultLoadConfiguration.androidLoadControl!;
    expect(loadCfg.minBufferDuration, const Duration(seconds: 30));
    expect(loadCfg.maxBufferDuration, const Duration(seconds: 90));
    expect(loadCfg.bufferForPlaybackDuration, const Duration(milliseconds: 1500));
    expect(loadCfg.bufferForPlaybackAfterRebufferDuration, const Duration(seconds: 4));
    expect(loadCfg.prioritizeTimeOverSizeThresholds, isTrue);

    final cacheDir = await Directory.systemTemp.createTemp('audio_cache_lru_');
    try {
      final cache = AudioStreamCache(
        maxBytes: 10,
        maxFileBytes: 10,
        cacheDirOverride: cacheDir,
      );
      final oldFile = File('${cacheDir.path}/old.mp3')..writeAsBytesSync(List.filled(6, 1));
      await oldFile.setLastModified(DateTime.now().subtract(const Duration(minutes: 5)));
      final newFile = File('${cacheDir.path}/new.mp3')..writeAsBytesSync(List.filled(6, 2));
      await newFile.setLastModified(DateTime.now());
      await cache.evictIfNeeded();
      expect(await oldFile.exists(), isFalse);
      expect(await newFile.exists(), isTrue);
    } finally {
      await cacheDir.delete(recursive: true);
    }
  });
}
