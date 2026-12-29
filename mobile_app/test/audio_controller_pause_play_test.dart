import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:local_cloud_app/services/api_client.dart';
import 'package:local_cloud_app/services/audio_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

class FakeAudioPlayer implements AudioPlayer {
  final StreamController<Duration> _posCtrl = StreamController<Duration>.broadcast();
  final StreamController<Duration?> _durCtrl = StreamController<Duration?>.broadcast();
  final StreamController<int?> _idxCtrl = StreamController<int?>.broadcast();
  final StreamController<PlayerState> _stateCtrl = StreamController<PlayerState>.broadcast();
  final StreamController<PlaybackEvent> _eventCtrl = StreamController<PlaybackEvent>.broadcast();
  final StreamController<SequenceState> _seqStateCtrl = StreamController<SequenceState>.broadcast();

  ProcessingState _processingState = ProcessingState.ready;
  bool _playing = true;
  Duration _position = const Duration(seconds: 23);
  int playCalls = 0;
  int pauseCalls = 0;
  int stopCalls = 0;
  int setAudioSourcesCalls = 0;
  List<AudioSource> lastSources = const [];
  double lastVolume = 1.0;
  double lastSpeed = 1.0;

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
  List<AudioSource> get audioSources => lastSources;

  @override
  Future<void> removeAudioSourceRange(int start, int end) async {
    if (start >= 0 && end <= lastSources.length && start < end) {
      lastSources = [...lastSources]..removeRange(start, end);
    }
  }

  @override
  ProcessingState get processingState => _processingState;

  @override
  bool get playing => _playing;

  @override
  Duration get position => _position;

  void emitState(bool playing, ProcessingState proc) {
    _playing = playing;
    _processingState = proc;
    _stateCtrl.add(PlayerState(playing, proc));
  }

  void emitDuration(Duration d) => _durCtrl.add(d);

  void emitPosition(Duration p) {
    _position = p;
    _posCtrl.add(p);
  }

  @override
  Future<void> play() async {
    playCalls++;
    _playing = true;
    if (_processingState == ProcessingState.idle) {
      _processingState = ProcessingState.ready;
    }
    _stateCtrl.add(PlayerState(true, _processingState));
  }

  @override
  Future<void> pause() async {
    pauseCalls++;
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
  Future<void> seek(Duration? position, {int? index}) async {
    if (position != null) {
      _position = position;
      _posCtrl.add(position);
    }
  }

  @override
  Future<Duration?> setAudioSources(
    List<AudioSource> children, {
    bool preload = true,
    int? initialIndex,
    Duration? initialPosition,
    ShuffleOrder? shuffleOrder,
  }) async {
    setAudioSourcesCalls++;
    lastSources = List<AudioSource>.from(children);
    _processingState = ProcessingState.ready;
    _stateCtrl.add(PlayerState(_playing, ProcessingState.ready));
    _durCtrl.add(const Duration(minutes: 5, seconds: 16));
    return const Duration(minutes: 5, seconds: 16);
  }

  @override
  Future<void> setVolume(double volume) async {
    lastVolume = volume;
  }

  @override
  Future<void> setSpeed(double speed) async {
    lastSpeed = speed;
  }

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

class _TestApiClient extends CloudApiClient {
  _TestApiClient() : super(baseUrl: 'http://127.0.0.1:8000');

  @override
  Future<String> resolvePlayableStreamUrl(String rawUrl) async => rawUrl;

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

List<Map<String, dynamic>> _sampleQueue() => [
      {
        'id': 101,
        'drive': 'SSD_A',
        'rel_path': 'Music/SongOne.mp3',
        'title': 'Song One',
        'artist': 'Artist One',
        'album': 'Album One',
        'duration': 316,
      },
      {
        'id': 102,
        'drive': 'SSD_A',
        'rel_path': 'Music/SongTwo.mp3',
        'title': 'Song Two',
        'artist': 'Artist Two',
        'album': 'Album Two',
        'duration': 210,
      },
      {
        'id': 103,
        'drive': 'SSD_A',
        'rel_path': 'Music/SongThree.mp3',
        'title': 'Song Three',
        'artist': 'Artist Three',
        'album': 'Album Three',
        'duration': 185,
      },
    ];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('togglePlay 10 times with shuffle=true never mutates currentIndex or currentTrack', () async {
    final created = <FakeAudioPlayer>[];
    final controller = AudioController(
      _TestApiClient(),
      debugPlayerFactory: ({bool attachEffects = false}) {
        final p = FakeAudioPlayer();
        created.add(p);
        return p;
      },
      loadPreferences: false,
    );

    final q = _sampleQueue();
    await controller.playFromQueue(q[0], q);
    await Future<void>.delayed(Duration.zero);

    final activePlayer = created.first;
    controller.shuffle = true;
    controller.duration = const Duration(minutes: 5, seconds: 16);
    activePlayer.emitPosition(const Duration(seconds: 23));
    await Future<void>.delayed(Duration.zero);

    final initialTrackId = controller.currentTrack!['id'];
    for (int i = 0; i < 10; i++) {
      await controller.togglePlay();
      await Future<void>.delayed(Duration.zero);
      expect(controller.currentIndex, 0);
      expect(controller.currentTrack!['id'], initialTrackId);
      expect(controller.queue.length, 3);
      expect(controller.isPlaying, i.isEven ? false : true);
      expect(controller.position, const Duration(seconds: 23));
    }

    expect(activePlayer.pauseCalls, 5);
    expect(activePlayer.playCalls, greaterThanOrEqualTo(5));
    controller.dispose();
  });

  test('swapping decks cancels old listeners so old deck completed never fires next()', () async {
    final controller = AudioController(
      _TestApiClient(),
      debugPlayerFactory: ({bool attachEffects = false}) => FakeAudioPlayer(),
      loadPreferences: false,
    );

    final q = _sampleQueue();
    await controller.playFromQueue(q[0], q);
    await Future<void>.delayed(Duration.zero);
    final oldDeck = controller.player as FakeAudioPlayer;

    final newDeck = FakeAudioPlayer();
    controller.debugAttachDeckForTest(newDeck, markLoaded: true);
    controller.shuffle = true;

    // Emit completed & index/error events on the old swapped-out deck: must be ignored completely.
    oldDeck.emitState(false, ProcessingState.ready);
    oldDeck.emitState(false, ProcessingState.completed);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(controller.currentIndex, 0);
    expect(controller.currentTrack!['id'], 101);

    // Emit a non-edge completed event on newDeck directly from idle -> completed: ignored.
    newDeck.emitState(false, ProcessingState.idle);
    newDeck.emitState(false, ProcessingState.completed);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(controller.currentIndex, 0);

    // Genuine ready -> completed transition advances once.
    newDeck.emitState(true, ProcessingState.ready);
    newDeck.emitState(false, ProcessingState.completed);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(controller.currentIndex, isNot(0));
    controller.dispose();
  });

  test('next() and playAtIndex() stop previous decks cleanly and keep MediaItem synced', () async {
    final handler = NodeCloudAudioHandler();
    final created = <FakeAudioPlayer>[];
    final controller = AudioController(
      _TestApiClient(),
      audioHandler: handler,
      debugPlayerFactory: ({bool attachEffects = false}) {
        final p = FakeAudioPlayer();
        created.add(p);
        return p;
      },
      loadPreferences: false,
    );

    final q = _sampleQueue();
    await controller.playFromQueue(q[0], q);
    await Future<void>.delayed(Duration.zero);
    final p = created.first;
    final stopsAfterStart = p.stopCalls;

    await controller.playAtIndex(2);
    await Future<void>.delayed(Duration.zero);
    expect(p.stopCalls, greaterThan(stopsAfterStart));
    expect(controller.currentIndex, 2);
    expect(controller.currentTrack!['id'], 103);
    expect(handler.mediaItem.value?.title, 'Song Three');

    controller.repeatMode = RepeatState.all;
    await controller.next();
    await Future<void>.delayed(Duration.zero);
    expect(controller.currentIndex, 0);
    expect(controller.currentTrack!['id'], 101);
    expect(handler.mediaItem.value?.title, 'Song One');
    controller.dispose();
  });
}
