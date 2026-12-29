import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:just_audio/just_audio.dart';
import 'package:local_cloud_app/services/api_client.dart';
import 'package:local_cloud_app/services/audio_controller.dart';
import 'package:local_cloud_app/widgets/mini_player.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:shared_preferences/shared_preferences.dart';

class _LogAudioPlayer implements AudioPlayer {
  final List<String> events;
  _LogAudioPlayer(this.events);

  final _posCtrl = StreamController<Duration>.broadcast();
  final _durCtrl = StreamController<Duration?>.broadcast();
  final _idxCtrl = StreamController<int?>.broadcast();
  final _stateCtrl = StreamController<PlayerState>.broadcast();
  final _eventCtrl = StreamController<PlaybackEvent>.broadcast();
  final _seqStateCtrl = StreamController<SequenceState>.broadcast();

  ProcessingState _processingState = ProcessingState.ready;
  bool _playing = false;
  List<AudioSource> lastSources = const [];
  Duration lastSeek = Duration.zero;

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
  ProcessingState get processingState => _processingState;
  @override
  bool get playing => _playing;
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> setSpeed(double speed) async {}
  @override
  Future<void> seek(Duration? position, {int? index}) async {
    lastSeek = position ?? Duration.zero;
    events.add('audio.seek:${lastSeek.inSeconds}');
  }

  @override
  Future<Duration?> setAudioSources(
    List<AudioSource> children, {
    bool preload = true,
    int? initialIndex,
    Duration? initialPosition,
    ShuffleOrder? shuffleOrder,
  }) async {
    lastSources = children;
    _processingState = ProcessingState.ready;
    events.add('audio.setAudioSources');
    return const Duration(seconds: 200);
  }

  @override
  Future<void> play() async {
    _playing = true;
    events.add('audio.play');
  }

  @override
  Future<void> pause() async {
    _playing = false;
    events.add('audio.pause');
  }

  @override
  Future<void> stop() async {
    _playing = false;
    events.add('audio.stop');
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

class _FakeInlineMkPlayer implements mk.Player {
  final List<String> events;
  final Completer<void>? openGate;
  _FakeInlineMkPlayer(this.events, {this.openGate});

  final _posCtrl = StreamController<Duration>.broadcast();
  final _durCtrl = StreamController<Duration>.broadcast();
  final _compCtrl = StreamController<bool>.broadcast();
  final _state = _FakeMkState();

  @override
  mk.PlayerStream get stream => _FakeMkStream(
        pos: _posCtrl.stream,
        dur: _durCtrl.stream,
        completed: _compCtrl.stream,
      );

  @override
  mk.PlayerState get state => _state;

  @override
  Future<void> open(mk.Playable resource, {bool play = true}) async {
    events.add('video.open.start');
    if (openGate != null) {
      await openGate!.future;
    }
    events.add('video.open.done');
  }

  @override
  Future<void> setVolume(double volume) async {
    events.add('video.volume:$volume');
  }

  @override
  Future<void> stop() async {
    events.add('video.stop');
  }

  @override
  Future<void> dispose() async {
    events.add('video.dispose');
    await _posCtrl.close();
    await _durCtrl.close();
    await _compCtrl.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeMkState implements mk.PlayerState {
  @override
  Duration position = const Duration(seconds: 42);
  @override
  Duration duration = const Duration(seconds: 200);
  @override
  bool playing = true;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeMkStream implements mk.PlayerStream {
  final Stream<Duration> pos;
  final Stream<Duration> dur;
  @override
  final Stream<bool> completed;
  _FakeMkStream({required this.pos, required this.dur, required this.completed});

  @override
  Stream<Duration> get position => pos;
  @override
  Stream<Duration> get duration => dur;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _TestApiClient extends CloudApiClient {
  _TestApiClient() : super(baseUrl: 'http://127.0.0.1:8000', apiToken: 'tok') {
    debugSetHttpClient(MockClient((req) async => http.Response(jsonEncode({'ok': true}), 200)));
  }

  @override
  Future<String> resolvePlayableStreamUrl(String upstreamUrl) async => upstreamUrl;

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
        'id': 0,
        'drive': 'HDD_2',
        'rel_path': 'Music/VideoOne.mp4',
        'title': 'Video One',
        'artist': 'Artist 1',
        'album': 'Album 1',
        'duration': 200,
      },
      {
        'id': 0,
        'drive': 'HDD_2',
        'rel_path': 'Music/SongTwo.mp3',
        'title': 'Song Two',
        'artist': 'Artist 2',
        'album': 'Album 2',
        'duration': 180,
      },
    ];

Future<void> _flushAsync(WidgetTester tester) async {
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('Next and Previous in Watch Video mode stop inline player before starting new audio track', (tester) async {
    tester.view.physicalSize = const Size(1080, 2200);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(() => tester.view.resetPhysicalSize());

    final events = <String>[];
    final fakeAudio = _LogAudioPlayer(events);
    final api = _TestApiClient();
    final audio = AudioController(
      api,
      debugPlayerFactory: ({bool attachEffects = false}) => fakeAudio,
      loadPreferences: false,
    );

    final q = _sampleQueue();
    await audio.playFromQueue(q[0], q);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: NowPlayingSheet(
            audio: audio,
            api: api,
            debugInlinePlayerFactory: () async => _FakeInlineMkPlayer(events),
          ),
        ),
      ),
    );

    // Enter Watch Video mode
    await tester.tap(find.byTooltip('Watch Video'));
    await _flushAsync(tester);
    expect(audio.hasExternalVideoStopper, isTrue);

    events.clear();
    // Press Next while Watch Video mode is active
    await tester.tap(find.byIcon(Icons.skip_next));
    await _flushAsync(tester);

    final stopIdx = events.indexOf('video.stop');
    final audioStartIdx = events.indexOf('audio.setAudioSources');
    expect(stopIdx, isNonNegative);
    expect(audioStartIdx, greaterThan(stopIdx));
    expect(audio.currentIndex, 1);
    expect(audio.hasExternalVideoStopper, isFalse);

    // Re-enter Watch Video mode on track 0 via Previous
    await tester.runAsync(() => audio.playAtIndex(0));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Watch Video'));
    await _flushAsync(tester);

    events.clear();
    await tester.tap(find.byIcon(Icons.skip_previous));
    await _flushAsync(tester);

    final prevStopIdx = events.indexOf('video.stop');
    final prevAudioIdx = events.indexOf('audio.setAudioSources');
    expect(prevStopIdx, isNonNegative);
    expect(prevAudioIdx, greaterThan(prevStopIdx));
    expect(audio.currentIndex, 1);

    audio.dispose();
  });

  testWidgets('External AudioController skip (lock-screen/headset) invokes stopper and tears down inline player', (tester) async {
    tester.view.physicalSize = const Size(1080, 2200);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(() => tester.view.resetPhysicalSize());

    final events = <String>[];
    final fakeAudio = _LogAudioPlayer(events);
    final api = _TestApiClient();
    final audio = AudioController(
      api,
      debugPlayerFactory: ({bool attachEffects = false}) => fakeAudio,
      loadPreferences: false,
    );

    final q = _sampleQueue();
    await audio.playFromQueue(q[0], q);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: NowPlayingSheet(
            audio: audio,
            api: api,
            debugInlinePlayerFactory: () async => _FakeInlineMkPlayer(events),
          ),
        ),
      ),
    );

    await tester.tap(find.byTooltip('Watch Video'));
    await _flushAsync(tester);
    expect(audio.hasExternalVideoStopper, isTrue);

    events.clear();
    // Simulate lock-screen/headset external skip
    await tester.runAsync(() => audio.next());
    await tester.pumpAndSettle();

    final stopIdx = events.indexOf('video.stop');
    final audioIdx = events.indexOf('audio.setAudioSources');
    expect(stopIdx, isNonNegative);
    expect(audioIdx, greaterThan(stopIdx));
    expect(audio.hasExternalVideoStopper, isFalse);

    audio.dispose();
  });

  testWidgets('Rapid Next while inline video open() is pending cancels stale video and plays only new track', (tester) async {
    tester.view.physicalSize = const Size(1080, 2200);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(() => tester.view.resetPhysicalSize());

    final events = <String>[];
    final openGate = Completer<void>();
    final fakeAudio = _LogAudioPlayer(events);
    final api = _TestApiClient();
    final audio = AudioController(
      api,
      debugPlayerFactory: ({bool attachEffects = false}) => fakeAudio,
      loadPreferences: false,
    );

    final q = _sampleQueue();
    await audio.playFromQueue(q[0], q);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: NowPlayingSheet(
            audio: audio,
            api: api,
            debugInlinePlayerFactory: () async => _FakeInlineMkPlayer(events, openGate: openGate),
          ),
        ),
      ),
    );

    // Trigger Watch Video where open() hangs on openGate
    await tester.tap(find.byTooltip('Watch Video'));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
    expect(events, contains('video.open.start'));

    // Tap Next BEFORE openGate resolves
    await tester.tap(find.byIcon(Icons.skip_next));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
    openGate.complete();
    await _flushAsync(tester);

    expect(events, contains('video.stop'));
    expect(events, contains('video.dispose'));
    expect(audio.currentIndex, 1);

    audio.dispose();
  });

  testWidgets('Toggling back from Watch Video to Audio stops inline player first and resumes AudioController at saved position', (tester) async {
    tester.view.physicalSize = const Size(1080, 2200);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(() => tester.view.resetPhysicalSize());

    final events = <String>[];
    final fakeAudio = _LogAudioPlayer(events);
    final api = _TestApiClient();
    final audio = AudioController(
      api,
      debugPlayerFactory: ({bool attachEffects = false}) => fakeAudio,
      loadPreferences: false,
    );

    final q = _sampleQueue();
    await audio.playFromQueue(q[0], q);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: NowPlayingSheet(
            audio: audio,
            api: api,
            debugInlinePlayerFactory: () async => _FakeInlineMkPlayer(events),
          ),
        ),
      ),
    );

    await tester.tap(find.byTooltip('Watch Video'));
    await _flushAsync(tester);
    events.clear();

    // Toggle back to Audio mode
    await tester.tap(find.byTooltip('Switch to Audio'));
    await _flushAsync(tester);

    final stopIdx = events.indexOf('video.stop');
    final seekIdx = events.indexOf('audio.seek:42');
    final playIdx = events.indexOf('audio.play');
    expect(stopIdx, isNonNegative);
    expect(seekIdx, greaterThan(stopIdx));
    expect(playIdx, greaterThan(seekIdx));
    expect(audio.hasExternalVideoStopper, isFalse);

    audio.dispose();
  });
}
