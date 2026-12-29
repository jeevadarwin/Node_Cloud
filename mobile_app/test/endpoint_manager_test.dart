import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:local_cloud_app/services/api_client.dart';
import 'package:local_cloud_app/services/endpoint_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('prefers LAN when local /api/health returns matching server_id', () async {
    int wifiBindCount = 0;
    int unbindCount = 0;
    bool onlineCalled = false;

    final em = EndpointManager(
      localBaseUrl: 'https://192.168.137.1:8000',
      remoteBaseUrl: 'https://nodecloud.example.com',
      expectedServerId: 'srv-uuid-123',
      isOnWifiFn: () async => true,
      bindWifiFn: () async {
        wifiBindCount++;
        return true;
      },
      unbindNetworkFn: () async {
        unbindCount++;
      },
      clientFactory: () => MockClient((req) async {
        if (req.url.toString() == 'https://192.168.137.1:8000/api/health') {
          return http.Response(
            jsonEncode({'ok': true, 'server_id': 'srv-uuid-123'}),
            200,
          );
        }
        onlineCalled = true;
        return http.Response('unexpected', 500);
      }),
    );

    final mode = await em.refreshRoute(force: true);
    expect(mode, RouteMode.lan);
    expect(em.routeMode, RouteMode.lan);
    expect(em.activeBaseUrl, 'https://192.168.137.1:8000');
    expect(em.lastLatencyMs, isNotNull);
    expect(wifiBindCount, 1);
    expect(unbindCount, 0);
    expect(onlineCalled, isFalse);
  });

  test('rejects spoofed LAN host with mismatched server_id and fails over to remote', () async {
    int unbindCount = 0;

    final em = EndpointManager(
      localBaseUrl: 'https://192.168.137.1:8000',
      remoteBaseUrl: 'https://nodecloud.example.com',
      expectedServerId: 'srv-expected-1',
      isOnWifiFn: () async => true,
      bindWifiFn: () async => true,
      unbindNetworkFn: () async {
        unbindCount++;
      },
      clientFactory: () => MockClient((req) async {
        if (req.url.host == '192.168.137.1') {
          return http.Response(
            jsonEncode({'ok': true, 'server_id': 'rogue-server-999'}),
            200,
          );
        }
        if (req.url.toString() == 'https://nodecloud.example.com/api/health') {
          return http.Response(
            jsonEncode({'ok': true, 'server_id': 'srv-expected-1'}),
            200,
          );
        }
        return http.Response('not found', 404);
      }),
    );

    final mode = await em.refreshRoute(force: true);
    expect(mode, RouteMode.online);
    expect(em.activeBaseUrl, 'https://nodecloud.example.com');
    expect(unbindCount, greaterThanOrEqualTo(1));
  });

  test('fails over to online on LAN timeout and returns to LAN when local becomes reachable', () async {
    bool lanReachable = false;
    int bindCalls = 0;
    int unbindCalls = 0;

    final em = EndpointManager(
      localBaseUrl: 'https://192.168.137.1:8000',
      remoteBaseUrl: 'https://nodecloud.example.com',
      expectedServerId: 'srv-1',
      lanTimeout: const Duration(milliseconds: 80),
      onlineTimeout: const Duration(milliseconds: 300),
      lanPollInterval: const Duration(hours: 1),
      isOnWifiFn: () async => true,
      bindWifiFn: () async {
        bindCalls++;
        return true;
      },
      unbindNetworkFn: () async {
        unbindCalls++;
      },
      clientFactory: () => MockClient((req) async {
        if (req.url.host == '192.168.137.1') {
          if (!lanReachable) {
            await Future<void>.delayed(const Duration(milliseconds: 250));
          }
          return http.Response(
            jsonEncode({'ok': true, 'server_id': 'srv-1'}),
            200,
          );
        }
        if (req.url.host == 'nodecloud.example.com') {
          return http.Response(
            jsonEncode({'ok': true, 'server_id': 'srv-1'}),
            200,
          );
        }
        return http.Response('err', 500);
      }),
    );

    final initialMode = await em.refreshRoute(force: true);
    expect(initialMode, RouteMode.online);
    expect(em.activeBaseUrl, 'https://nodecloud.example.com');
    expect(unbindCalls, greaterThanOrEqualTo(1));

    // While still unreachable, probeLanReturnOnce stays online & re-unbinds
    expect(await em.probeLanReturnOnce(), isFalse);
    expect(em.routeMode, RouteMode.online);

    // Once laptop hotspot comes back online, probeLanReturnOnce switches back to LAN
    lanReachable = true;
    final switchedBack = await em.probeLanReturnOnce();
    expect(switchedBack, isTrue);
    expect(em.routeMode, RouteMode.lan);
    expect(em.activeBaseUrl, 'https://192.168.137.1:8000');
    expect(bindCalls, greaterThanOrEqualTo(2));
    em.dispose();
  });

  test('respects RoutePreference.onlineOnly and RoutePreference.lanOnly', () async {
    final em = EndpointManager(
      localBaseUrl: 'https://192.168.137.1:8000',
      remoteBaseUrl: 'https://nodecloud.example.com',
      expectedServerId: 'srv-1',
      isOnWifiFn: () async => true,
      bindWifiFn: () async => true,
      unbindNetworkFn: () async {},
      clientFactory: () => MockClient((req) async {
        if (req.url.host == 'nodecloud.example.com') {
          return http.Response(
            jsonEncode({'ok': true, 'server_id': 'srv-1'}),
            200,
          );
        }
        throw const SocketException('LAN down');
      }),
    );

    await em.saveConfig(preference: RoutePreference.onlineOnly);
    expect(await em.refreshRoute(force: true), RouteMode.online);
    expect(em.activeBaseUrl, 'https://nodecloud.example.com');

    await em.saveConfig(preference: RoutePreference.lanOnly);
    expect(await em.refreshRoute(force: true), RouteMode.offline);
    em.dispose();
  });

  test('CloudApiClient dynamically resolves media URLs and retries GET after LAN -> Online failover', () async {
    bool lanDown = false;
    final em = EndpointManager(
      localBaseUrl: 'https://192.168.137.1:8000',
      remoteBaseUrl: 'https://nodecloud.example.com',
      expectedServerId: 'srv-1',
      isOnWifiFn: () async => true,
      bindWifiFn: () async => true,
      unbindNetworkFn: () async {},
      clientFactory: () => MockClient((req) async {
        if (req.url.host == '192.168.137.1') {
          if (lanDown) throw const SocketException('Hotspot dropped');
          return http.Response(jsonEncode({'ok': true, 'server_id': 'srv-1'}), 200);
        }
        if (req.url.host == 'nodecloud.example.com') {
          return http.Response(jsonEncode({'ok': true, 'server_id': 'srv-1'}), 200);
        }
        return http.Response('err', 500);
      }),
    );

    final api = CloudApiClient(
      apiToken: 'tok_test',
      endpointManager: em,
    );
    expect(api.photoThumbUrl(7), 'https://192.168.137.1:8000/api/photos/7/thumb');
    expect(api.musicCoverUrl(12), 'https://192.168.137.1:8000/api/music/cover/12');
    expect(
      api.streamUrl('HDD_1', 'Music/track.mp3'),
      'https://192.168.137.1:8000/api/stream?drive=HDD_1&path=Music%2Ftrack.mp3',
    );
    expect(api.videoThumbnailUrl(9), 'https://192.168.137.1:8000/api/videos/9/thumbnail');

    final requestedHosts = <String>[];
    api.debugSetHttpClient(MockClient((req) async {
      requestedHosts.add(req.url.host);
      if (req.url.host == '192.168.137.1' && lanDown) {
        throw const SocketException('Hotspot dropped mid-session');
      }
      if (req.url.path == '/api/storage') {
        return http.Response(jsonEncode({'drives': [{'drive': 'SSD_A'}]}), 200);
      }
      if (req.url.path == '/api/ping') {
        return http.Response(jsonEncode({'ok': true, 'auth_required': true}), 200);
      }
      return http.Response('{}', 200);
    }));

    lanDown = true;
    final drives = await api.getStorage();
    expect(drives, hasLength(1));
    expect(em.routeMode, RouteMode.online);
    expect(requestedHosts, contains('nodecloud.example.com'));
    expect(api.photoThumbUrl(7), 'https://nodecloud.example.com/api/photos/7/thumb');
    expect(api.musicCoverUrl(12), 'https://nodecloud.example.com/api/music/cover/12');
    expect(
      api.streamUrl('HDD_1', 'Music/track.mp3'),
      'https://nodecloud.example.com/api/stream?drive=HDD_1&path=Music%2Ftrack.mp3',
    );
    expect(api.videoThumbnailUrl(9), 'https://nodecloud.example.com/api/videos/9/thumbnail');
    em.dispose();
  });
}
