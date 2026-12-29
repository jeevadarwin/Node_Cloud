import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:local_cloud_app/services/api_client.dart';
import 'package:local_cloud_app/services/offline_music_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('OfflineMusicService isolates tracks by serverId and profileId', () async {
    SharedPreferences.setMockInitialValues({});
    final tmpDir = await Directory.systemTemp.createTemp('nc_offline_test_');
    addTearDown(() async {
      if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
    });

    final f1 = File('${tmpDir.path}/a.mp3')..writeAsBytesSync(List.filled(64, 1));
    final f2 = File('${tmpDir.path}/b.mp3')..writeAsBytesSync(List.filled(64, 2));

    final api = CloudApiClient(baseUrl: 'http://127.0.0.1:8000', apiToken: 'tok1');
    api.savedServerId = 'srv-A';
    api.profileId = 1;

    final svc = OfflineMusicService(api: api, baseDirOverride: tmpDir);
    await svc.init();

    await svc.debugRegisterEntryForTest(
      serverId: 'srv-A',
      profileId: 1,
      trackId: 1,
      localPath: f1.path,
      title: 'Owner Song',
    );
    await svc.debugRegisterEntryForTest(
      serverId: 'srv-A',
      profileId: 2,
      trackId: 1,
      localPath: f2.path,
      title: 'Guest Song',
    );

    expect(svc.offlineTracks.length, 1);
    expect(svc.offlineTracks.first['title'], 'Owner Song');
    expect(svc.localAudioPath(1), f1.path);

    // Switch active profile to 2
    api.profileId = 2;
    expect(svc.offlineTracks.length, 1);
    expect(svc.offlineTracks.first['title'], 'Guest Song');
    expect(svc.localAudioPath(1), f2.path);

    // Switch serverId -> isolated empty list
    api.savedServerId = 'srv-B';
    expect(svc.offlineTracks, isEmpty);
    expect(svc.isTrackOffline(1), isFalse);
  });

  test('CloudApiClient auth circuit breaker trips on 401 and resets on saveToken', () async {
    SharedPreferences.setMockInitialValues({});
    int calls = 0;
    final mockClient = MockClient((req) async {
      calls++;
      if (calls == 1) {
        return http.Response(jsonEncode({'reason': 'invalid_token'}), 401);
      }
      return http.Response(jsonEncode({'device_name': 'TestPhone', 'role': 'admin', 'profile_id': 1}), 200);
    });

    final api = CloudApiClient(baseUrl: 'http://127.0.0.1:8000', apiToken: 'bad');
    api.debugSetHttpClient(mockClient);

    final events = <String>[];
    final sub = api.authRequiredStream.listen(events.add);
    addTearDown(sub.cancel);

    await expectLater(api.fetchAuthMe(), throwsA(isA<UnauthorizedException>()));
    expect(api.isAuthSuspended, isTrue);
    expect(calls, 1);

    // Subsequent calls must short-circuit without hitting network!
    await expectLater(api.fetchAuthMe(), throwsA(isA<UnauthorizedException>()));
    expect(calls, 1);

    await Future<void>.delayed(Duration.zero);
    expect(events, ['invalid_token']);

    // Re-entering valid token resets circuit breaker
    await api.saveToken('good_token');
    expect(api.isAuthSuspended, isFalse);
    final me = await api.fetchAuthMe();
    expect(me['device_name'], 'TestPhone');
    expect(calls, 2);
  });
}
