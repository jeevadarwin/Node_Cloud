import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:local_cloud_app/services/endpoint_manager.dart';
import 'package:local_cloud_app/services/pairing_token.dart';
import 'package:local_cloud_app/services/tailcat_bridge.dart';
import 'package:shared_preferences/shared_preferences.dart';

String _nc1(Map<String, Object?> value) =>
    'NC1.${base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '')}';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('parses the optional Tailcat address and legacy NC1 remains valid', () {
    const address = 'tcAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
    final payload = PairingTokenParser.parse(
      _nc1({
        'v': 1,
        't': 'device-token',
        'l': 'http://192.168.1.3:8000',
        'di': 42,
        'tc': address,
      }),
    );
    expect(payload.tailcatAddress, address);
    expect(payload.deviceId, 42);
    final old = PairingTokenParser.parse(
      _nc1({'v': 1, 't': 'device-token', 'l': 'http://192.168.1.3:8000'}),
    );
    expect(old.tailcatAddress, isEmpty);
  });

  test(
    'Auto fails over from LAN to Tailcat and persists the forwarder lifecycle',
    () async {
      const address = 'tcBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB';
      final forwarder = MockTailcatForwarder(port: 43210);
      var sawTailcat = false;
      final manager = EndpointManager(
        localBaseUrl: 'http://192.168.1.3:8000',
        tailcatForwarder: forwarder,
        expectedServerId: 'server-1',
        isOnWifiFn: () async => false,
        clientFactory: () => MockClient((request) async {
          if (request.url.host == '127.0.0.1' && request.url.port == 43210) {
            sawTailcat = true;
            return http.Response(
              jsonEncode({'ok': true, 'server_id': 'server-1'}),
              200,
            );
          }
          return http.Response('offline', 503);
        }),
      );
      await manager.saveConfig(tailcatAddressValue: address);
      expect(forwarder.starts, 1);
      expect(forwarder.address, address);
      expect(forwarder.remotePort, 8000);
      expect(await manager.refreshRoute(force: true), RouteMode.online);
      expect(manager.activeBaseUrl, 'http://127.0.0.1:43210');
      expect(sawTailcat, isTrue);
      await manager.saveConfig(tailcatAddressValue: '');
      expect(forwarder.stops, greaterThanOrEqualTo(1));
      expect(manager.tailcatAddress, isEmpty);
      manager.dispose();
    },
  );

  test('Online Only probes Tailcat and does not probe LAN', () async {
    const address = 'tcCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC';
    final forwarder = MockTailcatForwarder(port: 43211);
    var lanProbes = 0;
    final manager = EndpointManager(
      localBaseUrl: 'http://192.168.1.3:8000',
      tailcatForwarder: forwarder,
      expectedServerId: 'server-1',
      isOnWifiFn: () async => true,
      clientFactory: () => MockClient((request) async {
        if (request.url.host == '192.168.1.3') lanProbes++;
        return http.Response(
          jsonEncode({'ok': true, 'server_id': 'server-1'}),
          200,
        );
      }),
    );
    await manager.saveConfig(
      tailcatAddressValue: address,
      preference: RoutePreference.onlineOnly,
    );
    expect(await manager.refreshRoute(force: true), RouteMode.online);
    expect(manager.activeBaseUrl, 'http://127.0.0.1:43211');
    expect(lanProbes, 0);
    manager.dispose();
  });

  test('Derives Tailcat loopback scheme from TLS fingerprint rather than localBaseUrl', () async {
    const address = 'tcDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD';
    final forwarder = MockTailcatForwarder(
      port: 43212,
      mockPath: 'direct',
    );
    final manager = EndpointManager(
      localBaseUrl: 'http://192.168.1.3:8000',
      expectedTlsFingerprint: 'AA' * 32,
      tailcatForwarder: forwarder,
      expectedServerId: 'server-1',
      isOnWifiFn: () async => false,
      clientFactory: () => MockClient((request) async {
        expect(request.url.scheme, 'https');
        return http.Response(
          jsonEncode({'ok': true, 'server_id': 'server-1'}),
          200,
        );
      }),
    );
    await manager.saveConfig(
      localUrl: '',
      tailcatAddressValue: address,
      preference: RoutePreference.onlineOnly,
    );
    expect(manager.onlineBaseUrl, 'https://127.0.0.1:43212');
    expect(await manager.refreshRoute(force: true), RouteMode.online);
    expect(manager.tailcatPathInfo?.displayLabel, 'Direct P2P');

    // Clearing TLS fingerprint switches Tailcat loopback scheme back to http even if localUrl is https
    await manager.saveConfig(
      localUrl: 'https://192.168.1.3:8000',
      tlsFingerprint: '',
    );
    expect(manager.onlineBaseUrl, 'http://127.0.0.1:43212');
    manager.dispose();
  });

  test(
    'Restarts Tailcat forwarder when forced route refresh fails over a stale socket',
    () async {
      const address = 'tcEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEE';
      final forwarder = MockTailcatForwarder(port: 43215);
      var allowRecovery = false;
      final manager = EndpointManager(
        localBaseUrl: 'http://192.168.1.3:8000',
        tailcatForwarder: forwarder,
        expectedServerId: 'server-1',
        isOnWifiFn: () async => false,
        clientFactory: () => MockClient((request) async {
          if (request.url.host == '127.0.0.1' && request.url.port == 43215) {
            // Only succeed once server is back online (allowRecovery == true)
            if (allowRecovery && forwarder.starts >= 3) {
              return http.Response(
                jsonEncode({'ok': true, 'server_id': 'server-1'}),
                200,
              );
            }
          }
          return http.Response('offline', 503);
        }),
      );
      await manager.saveConfig(
        tailcatAddressValue: address,
        preference: RoutePreference.onlineOnly,
      );
      expect(forwarder.starts, 1);

      expect(await manager.refreshRoute(), RouteMode.offline);
      allowRecovery = true;
      expect(await manager.refreshRouteOnResume(), RouteMode.online);
      expect(forwarder.stops, greaterThanOrEqualTo(2));
      expect(forwarder.starts, 3);
      expect(manager.activeBaseUrl, 'http://127.0.0.1:43215');
      manager.dispose();
    },
  );

  test(
    'EndpointManager restarts Tailcat forwarder whenever online health probe fails before going Offline',
    () async {
      const address = 'tcFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF';
      final forwarder = MockTailcatForwarder(port: 43216);
      var allowSuccess = false;
      final manager = EndpointManager(
        localBaseUrl: 'http://192.168.1.3:8000',
        tailcatForwarder: forwarder,
        expectedServerId: 'server-1',
        isOnWifiFn: () async => false,
        clientFactory: () => MockClient((request) async {
          if (request.url.host == '127.0.0.1' && request.url.port == 43216) {
            // Only succeed after forwarder.reconnect()/restart increments starts past 1
            if (allowSuccess && forwarder.starts >= 2) {
              return http.Response(
                jsonEncode({'ok': true, 'server_id': 'server-1'}),
                200,
              );
            }
          }
          return http.Response('offline', 503);
        }),
      );
      await manager.saveConfig(
        tailcatAddressValue: address,
        preference: RoutePreference.onlineOnly,
      );
      expect(forwarder.starts, 1);

      // Simulate server restart: online probe fails once, triggers forwarder restart,
      // and succeeds cleanly on the very next probe without requiring force-close.
      allowSuccess = true;
      expect(await manager.refreshRoute(), RouteMode.online);
      expect(forwarder.reconnects, greaterThanOrEqualTo(1));
      expect(forwarder.starts, greaterThanOrEqualTo(2));
      expect(manager.activeBaseUrl, 'http://127.0.0.1:43216');
      manager.dispose();
    },
  );

  test('upgrades http localUrl to https when tlsFingerprint is present', () {
    final nc1 = PairingTokenParser.parse(
      _nc1({
        'v': 1,
        't': 'device-token',
        'l': 'http://192.168.43.10:8000',
        'f': 'AB' * 32,
      }),
    );
    expect(nc1.localUrl, 'https://192.168.43.10:8000');

    final legacyJson = PairingTokenParser.parse(
      jsonEncode({
        'token': 'device-token',
        'local_url': 'http://192.168.43.10:8000',
        'tls_fingerprint': 'CD' * 32,
      }),
    );
    expect(legacyJson.localUrl, 'https://192.168.43.10:8000');
  });

  test(
    'Auto mode still probes private hotspot LAN URL when Wi-Fi client mode is off',
    () async {
      const address = 'tcGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGG';
      final forwarder = MockTailcatForwarder(port: 43218);
      var bindCalls = 0;
      var lanProbes = 0;
      final manager = EndpointManager(
        localBaseUrl: 'https://192.168.43.5:8000',
        tailcatForwarder: forwarder,
        expectedServerId: 'server-hotspot',
        isOnWifiFn: () async => false, // Mobile Hotspot reports non-Wi-Fi
        bindWifiFn: () async {
          bindCalls++;
          return true;
        },
        clientFactory: () => MockClient((request) async {
          if (request.url.host == '192.168.43.5' &&
              request.url.path == '/api/health') {
            lanProbes++;
            return http.Response(
              jsonEncode({'ok': true, 'server_id': 'server-hotspot'}),
              200,
            );
          }
          return http.Response('offline', 503);
        }),
      );
      await manager.saveConfig(
        tailcatAddressValue: address,
        preference: RoutePreference.auto,
      );
      expect(await manager.refreshRoute(force: true), RouteMode.lan);
      expect(lanProbes, 1);
      expect(bindCalls, 0);
      expect(manager.activeBaseUrl, 'https://192.168.43.5:8000');
      manager.dispose();
    },
  );

  test(
    'Slow Tailcat reconnect does not block forced LAN probe in Auto mode',
    () async {
      const address = 'tcHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHH';
      final slowForwarder = _SlowReconnectMockForwarder(
        port: 43219,
        reconnectDelay: const Duration(milliseconds: 500),
      );
      var lanReachable = false;
      final manager = EndpointManager(
        localBaseUrl: 'https://192.168.43.5:8000',
        tailcatForwarder: slowForwarder,
        expectedServerId: 'server-fast-lan',
        lanTimeout: const Duration(milliseconds: 120),
        onlineTimeout: const Duration(milliseconds: 600),
        isOnWifiFn: () async => true,
        bindWifiFn: () async => true,
        unbindNetworkFn: () async {},
        clientFactory: () => MockClient((request) async {
          if (request.url.host == '192.168.43.5') {
            if (lanReachable) {
              return http.Response(
                jsonEncode({'ok': true, 'server_id': 'server-fast-lan'}),
                200,
              );
            }
            return http.Response('offline', 503);
          }
          return http.Response('tailcat offline', 503);
        }),
      );
      await manager.saveConfig(
        tailcatAddressValue: address,
        preference: RoutePreference.auto,
      );

      // Start a refresh that will stall inside Tailcat reconnect, then bring LAN up
      // and call refreshRoute(force: true); forced LAN must succeed rapidly without waiting.
      final slowFuture = manager.refreshRoute();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      lanReachable = true;
      final sw = Stopwatch()..start();
      final fastMode = await manager.refreshRoute(force: true);
      sw.stop();

      expect(fastMode, RouteMode.lan);
      expect(manager.activeBaseUrl, 'https://192.168.43.5:8000');
      expect(sw.elapsedMilliseconds, lessThan(350));
      await slowFuture;
      expect(manager.routeMode, RouteMode.lan);
      manager.dispose();
    },
  );
}

class _SlowReconnectMockForwarder extends MockTailcatForwarder {
  final Duration reconnectDelay;
  _SlowReconnectMockForwarder({
    required super.port,
    required this.reconnectDelay,
  });

  @override
  Future<bool> reconnect() async {
    await Future<void>.delayed(reconnectDelay);
    return super.reconnect();
  }
}
