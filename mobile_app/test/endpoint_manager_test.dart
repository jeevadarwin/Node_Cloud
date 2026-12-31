import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:local_cloud_app/services/api_client.dart';
import 'package:local_cloud_app/services/endpoint_manager.dart';
import 'package:local_cloud_app/services/tailcat_bridge.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test(
    'prefers LAN when local /api/health returns matching server_id',
    () async {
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
    },
  );

  test('rejects spoofed LAN host with mismatched server_id and fails over to Tailcat', () async {
    int unbindCount = 0;
    final forwarder = MockTailcatForwarder(port: 43201);

    final em = EndpointManager(
      localBaseUrl: 'https://192.168.137.1:8000',
      tailcatForwarder: forwarder,
      expectedTlsFingerprint: 'AA' * 32,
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
        if (req.url.toString() == 'https://127.0.0.1:43201/api/health') {
          return http.Response(
            jsonEncode({'ok': true, 'server_id': 'srv-expected-1'}),
            200,
          );
        }
        return http.Response('not found', 404);
      }),
    );

    await em.saveConfig(tailcatAddressValue: 'tcTESTADDR1111111111111111111111111111111111');
    final mode = await em.refreshRoute(force: true);
    expect(mode, RouteMode.online);
    expect(em.activeBaseUrl, 'https://127.0.0.1:43201');
    expect(unbindCount, greaterThanOrEqualTo(1));
  });

  test('fails over to online on LAN timeout and returns to LAN when local becomes reachable', () async {
    bool lanReachable = false;
    int bindCalls = 0;
    int unbindCalls = 0;
    final forwarder = MockTailcatForwarder(port: 43202);

    final em = EndpointManager(
      localBaseUrl: 'https://192.168.137.1:8000',
      tailcatForwarder: forwarder,
      expectedTlsFingerprint: 'AA' * 32,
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
        if (req.url.host == '127.0.0.1' && req.url.port == 43202) {
          return http.Response(
            jsonEncode({'ok': true, 'server_id': 'srv-1'}),
            200,
          );
        }
        return http.Response('err', 500);
      }),
    );

    await em.saveConfig(tailcatAddressValue: 'tcTESTADDR2222222222222222222222222222222222');
    final initialMode = await em.refreshRoute(force: true);
    expect(initialMode, RouteMode.online);
    expect(em.activeBaseUrl, 'https://127.0.0.1:43202');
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

  test(
    'online-only uses Tailcat and does not fall back to a custom remote URL',
    () async {
      var customRemoteProbes = 0;
      final em = EndpointManager(
        localBaseUrl: 'https://192.168.137.1:8000',
        remoteBaseUrl: 'https://nodecloud.example.com',
        expectedServerId: 'srv-1',
        isOnWifiFn: () async => true,
        bindWifiFn: () async => true,
        unbindNetworkFn: () async {},
        clientFactory: () => MockClient((req) async {
          if (req.url.host == 'nodecloud.example.com') {
            customRemoteProbes++;
            return http.Response(
              jsonEncode({'ok': true, 'server_id': 'srv-1'}),
              200,
            );
          }
          throw const SocketException('LAN down');
        }),
      );

      await em.saveConfig(preference: RoutePreference.onlineOnly);
      expect(await em.refreshRoute(force: true), RouteMode.offline);
      expect(customRemoteProbes, 0);

      await em.saveConfig(preference: RoutePreference.lanOnly);
      expect(await em.refreshRoute(force: true), RouteMode.offline);
      em.dispose();
    },
  );

  test(
    'CloudApiClient keeps using LAN/Tailcat and ignores custom remote URL',
    () async {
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

      final api = CloudApiClient(apiToken: 'tok_test', endpointManager: em);
      expect(
        api.photoThumbUrl(7),
        'https://192.168.137.1:8000/api/photos/7/thumb',
      );
      expect(
        api.musicCoverUrl(12),
        'https://192.168.137.1:8000/api/music/cover/12',
      );
      expect(
        api.streamUrl('HDD_1', 'Music/track.mp3'),
        'https://192.168.137.1:8000/api/stream?drive=HDD_1&path=Music%2Ftrack.mp3',
      );
      expect(
        api.videoThumbnailUrl(9),
        'https://192.168.137.1:8000/api/videos/9/thumbnail',
      );

      final requestedHosts = <String>[];
      api.debugSetHttpClient(
        MockClient((req) async {
          requestedHosts.add(req.url.host);
          if (req.url.host == '192.168.137.1' && lanDown) {
            throw const SocketException('Hotspot dropped mid-session');
          }
          if (req.url.path == '/api/storage') {
            return http.Response(
              jsonEncode({
                'drives': [
                  {'drive': 'SSD_A'},
                ],
              }),
              200,
            );
          }
          if (req.url.path == '/api/ping') {
            return http.Response(
              jsonEncode({'ok': true, 'auth_required': true}),
              200,
            );
          }
          return http.Response('{}', 200);
        }),
      );

      lanDown = true;
      await expectLater(api.getStorage(), throwsA(anything));
      expect(em.routeMode, RouteMode.offline);
      expect(requestedHosts, isNot(contains('nodecloud.example.com')));
      expect(
        api.photoThumbUrl(7),
        'https://192.168.137.1:8000/api/photos/7/thumb',
      );
      expect(
        api.musicCoverUrl(12),
        'https://192.168.137.1:8000/api/music/cover/12',
      );
      expect(
        api.streamUrl('HDD_1', 'Music/track.mp3'),
        'https://192.168.137.1:8000/api/stream?drive=HDD_1&path=Music%2Ftrack.mp3',
      );
      expect(
        api.videoThumbnailUrl(9),
        'https://192.168.137.1:8000/api/videos/9/thumbnail',
      );
      em.dispose();
    },
  );

  test(
    'CloudApiClient saveUrl updates active URL immediately and uses separate media pool from API pool',
    () async {
      final api = CloudApiClient(
        baseUrl: 'http://192.168.1.50:8000',
      );
      // Production clients expose two distinct HTTP pools so media traffic never starves probes.
      expect(identical(api.httpClient, api.mediaHttpClient), isFalse);

      var notifiedUrls = <String>[];
      api.endpointManager.addListener(() {
        notifiedUrls.add(api.baseUrl);
      });

      final em = EndpointManager(
        localBaseUrl: 'http://192.168.1.50:8000',
        expectedServerId: 'srv-url-update',
        isOnWifiFn: () async => true,
        bindWifiFn: () async => true,
        unbindNetworkFn: () async {},
        clientFactory: () => MockClient((req) async {
          if (req.url.scheme == 'https' &&
              req.url.host == '192.168.1.50' &&
              req.url.path == '/api/health') {
            return http.Response(
              jsonEncode({'ok': true, 'server_id': 'srv-url-update'}),
              200,
            );
          }
          return http.Response('wrong scheme', 400);
        }),
      );
      final apiWithMock = CloudApiClient(endpointManager: em);
      String observedBannerBaseUrl = apiWithMock.baseUrl;
      em.addListener(() {
        observedBannerBaseUrl = apiWithMock.baseUrl;
      });

      await apiWithMock.saveUrl('https://192.168.1.50:8000', refresh: true);
      expect(apiWithMock.baseUrl, 'https://192.168.1.50:8000');
      expect(observedBannerBaseUrl, 'https://192.168.1.50:8000');
      expect(em.routeMode, RouteMode.lan);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('server_base_url'), 'https://192.168.1.50:8000');
      expect(
        prefs.getString('nodecloud_local_base_url'),
        'https://192.168.1.50:8000',
      );

      api.httpClient.close();
      api.mediaHttpClient.close();
      em.dispose();
    },
  );
}
