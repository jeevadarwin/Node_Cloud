import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:local_cloud_app/services/api_client.dart';
import 'package:local_cloud_app/services/endpoint_manager.dart';
import 'package:local_cloud_app/services/tailcat_bridge.dart';
import 'package:local_cloud_app/widgets/auth_network_image.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('SignedHttpFileService attaches fresh ECDSA PoP headers with unique nonce per call', () async {
    final seenNonces = <String>{};
    final seenCanonicalPayloads = <String>[];
    final seenHeaders = <Map<String, String>>[];
    final emptySha = sha256.convert(const <int>[]).toString();

    final em = EndpointManager(
      localBaseUrl: 'http://192.168.137.1:8000',
      expectedServerId: 'srv-1',
    );
    final api = CloudApiClient(apiToken: 'tok_img_1', endpointManager: em);
    api.savedServerId = 'srv-1';
    api.deviceId = 7;
    api.hardwareKeyRegistered = true;
    api.debugSignPayloadFn = (alias, payload) async {
      final text = utf8.decode(payload);
      seenCanonicalPayloads.add(text);
      return Uint8List.fromList(utf8.encode('sig_${seenCanonicalPayloads.length}'));
    };

    api.debugSetHttpClient(MockClient((req) async {
      seenHeaders.add(Map<String, String>.from(req.headers));
      final nonce = req.headers['X-Auth-Nonce'] ?? '';
      seenNonces.add(nonce);
      return http.Response.bytes(Uint8List.fromList([1, 2, 3, 4]), 200);
    }));

    final fs = api.createSignedFileService(maxConcurrent: 6);
    final r1 = await fs.get('http://192.168.137.1:8000/api/photos/15/thumb?w=400');
    await r1.content.drain<void>();
    final r2 = await fs.get('http://192.168.137.1:8000/api/photos/15/thumb?w=400');
    await r2.content.drain<void>();

    expect(r1.statusCode, 200);
    expect(r2.statusCode, 200);
    expect(seenNonces.length, 2);
    expect(seenHeaders, hasLength(2));

    for (int i = 0; i < 2; i++) {
      final h = seenHeaders[i];
      expect(h['X-API-Key'], 'tok_img_1');
      expect(h['X-Device-Id'], '7');
      expect(h['X-Auth-Timestamp'], isNotEmpty);
      expect(h['X-Auth-Nonce'], isNotEmpty);
      expect(h['X-Auth-Signature'], base64Encode(utf8.encode('sig_${i + 1}')));

      final parts = seenCanonicalPayloads[i].split('\n');
      expect(parts[0], 'GET');
      expect(parts[1], '/api/photos/15/thumb?w=400');
      expect(parts[2], h['X-Auth-Timestamp']);
      expect(parts[3], h['X-Auth-Nonce']);
      expect(parts[4], emptySha);
    }
    em.dispose();
  });

  test('SignedHttpFileService routes to activeBaseUrl on switch while AuthNetworkImage keeps host-independent cacheKey', () async {
    final requestedUris = <Uri>[];
    final forwarder = MockTailcatForwarder(port: 43205);
    final em = EndpointManager(
      localBaseUrl: 'http://192.168.137.1:8000',
      tailcatForwarder: forwarder,
      expectedServerId: 'srv-cache-1',
      isOnWifiFn: () async => false,
      unbindNetworkFn: () async {},
      clientFactory: () => MockClient((req) async {
        if (req.url.toString() == 'http://127.0.0.1:43205/api/health') {
          return http.Response(jsonEncode({'ok': true, 'server_id': 'srv-cache-1'}), 200);
        }
        return http.Response('err', 500);
      }),
    );
    await em.saveConfig(tailcatAddressValue: 'tcCACHE1111111111111111111111111111111111111');

    final api = CloudApiClient(apiToken: 'tok_img_2', endpointManager: em);
    api.savedServerId = 'srv-cache-1';
    api.deviceId = 3;
    api.hardwareKeyRegistered = true;
    api.debugSignPayloadFn = (alias, payload) async => Uint8List.fromList([9, 8, 7]);
    api.debugSetHttpClient(MockClient((req) async {
      requestedUris.add(req.url);
      return http.Response.bytes(Uint8List.fromList([5, 6, 7]), 200);
    }));

    final lanUrl = api.musicCoverUrl(42);
    final lanKey = AuthNetworkImage.cacheKeyForUrl(lanUrl, serverId: api.savedServerId);

    // Switch route from LAN -> Online (Tailcat)
    expect(await em.refreshRoute(force: true), RouteMode.online);
    final onlineUrl = api.musicCoverUrl(42);
    final onlineKey = AuthNetworkImage.cacheKeyForUrl(onlineUrl, serverId: api.savedServerId);

    expect(lanKey, 'nodecloud:srv-cache-1:/api/music/cover/42');
    expect(onlineKey, lanKey);

    // Fetching the old stale LAN URL through SignedHttpFileService resolves to live Tailcat URL
    final fs = api.createSignedFileService();
    final res = await fs.get(lanUrl);
    await res.content.drain<void>();

    expect(requestedUris, hasLength(1));
    expect(requestedUris.first.toString(), 'http://127.0.0.1:43205/api/music/cover/42');
    em.dispose();
  });

  test('SignedHttpFileService enforces bounded concurrency across 12 parallel fetches', () async {
    int currentInFlight = 0;
    int maxObserved = 0;

    final em = EndpointManager(localBaseUrl: 'http://127.0.0.1:8000', expectedServerId: 'srv-c');
    final api = CloudApiClient(apiToken: 'tok_conc', endpointManager: em);
    api.deviceId = 9;
    api.hardwareKeyRegistered = true;
    api.debugSignPayloadFn = (alias, payload) async => Uint8List.fromList([1, 2, 3]);
    api.debugSetHttpClient(MockClient((req) async {
      currentInFlight++;
      maxObserved = max(maxObserved, currentInFlight);
      await Future<void>.delayed(const Duration(milliseconds: 25));
      currentInFlight--;
      return http.Response.bytes(Uint8List.fromList([1, 2]), 200);
    }));

    final fs = api.createSignedFileService(maxConcurrent: 6);
    final responses = await Future.wait(
      List.generate(
        12,
        (i) => fs.get('http://127.0.0.1:8000/api/photos/${i + 1}/thumb'),
      ),
    );
    for (final r in responses) {
      expect(r.statusCode, 200);
      await r.content.drain<void>();
    }
    expect(maxObserved, lessThanOrEqualTo(6));
    expect(maxObserved, greaterThan(1));
    em.dispose();
  });
}
