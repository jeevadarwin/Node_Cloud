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
      final manager = EndpointManager(
        localBaseUrl: 'http://192.168.1.3:8000',
        tailcatForwarder: forwarder,
        expectedServerId: 'server-1',
        isOnWifiFn: () async => false,
        clientFactory: () => MockClient((request) async {
          if (request.url.host == '127.0.0.1' && request.url.port == 43215) {
            // Fail on initial start (starts == 1), succeed after restart (starts >= 2)
            if (forwarder.starts >= 2) {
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
      expect(await manager.refreshRouteOnResume(), RouteMode.online);
      expect(forwarder.stops, greaterThanOrEqualTo(1));
      expect(forwarder.starts, 2);
      expect(manager.activeBaseUrl, 'http://127.0.0.1:43215');
      manager.dispose();
    },
  );
}
