import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:local_cloud_app/services/api_client.dart';
import 'package:local_cloud_app/services/endpoint_manager.dart';
import 'package:local_cloud_app/services/sync_crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('SyncCrypto AES-256-GCM decrypts Python cryptography AESGCM envelope and rejects tampering', () {
    // Generated directly via Python cryptography.hazmat.primitives.ciphers.aead.AESGCM
    const keyB64 = 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=';
    const envelope = <String, dynamic>{
      'v': 1,
      'iv': 'AAECAwQFBgcICQoL',
      'ct': 'PCCkfqiKtn7SNOXnk9NaBfei90fKVHASXRDI5nEGddYvZNyFzK197RDCE4z64gZbgTRCoXilxqhJ8lhGcYfX1NJPtAz-ol8Pf3mbTMOte5hc670HEjwyHN_Hr_tByI29-8hp1tlTAhQ5nJm21va1dl18u-vG',
    };

    final decoded = SyncCrypto.decryptJsonEnvelope(envelope, keyB64);
    expect(decoded['remote_url'], 'https://new-cloud.trycloudflare.com');
    expect(decoded['server_id'], 'srv-sync-1');
    expect(decoded['updated_at'], 1798400000);

    // Wrong key rejects
    const wrongKeyB64 = '//////////////////////////////////////////8=';
    expect(
      () => SyncCrypto.decryptJsonEnvelope(envelope, wrongKeyB64),
      throwsFormatException,
    );

    // Tampered ciphertext rejects
    final tampered = <String, dynamic>{
      'v': 1,
      'iv': 'AAECAwQFBgcICQoL',
      'ct': 'QCCkfqiKtn7SNOXnk9NaBfei90fKVHASXRDI5nEGddYvZNyFzK197RDCE4z64gZbgTRCoXilxqhJ8lhGcYfX1NJPtAz-ol8Pf3mbTMOte5hc670HEjwyHN_Hr_tByI29-8hp1tlTAhQ5nJm21va1dl18u-vG',
    };
    expect(
      () => SyncCrypto.decryptJsonEnvelope(tampered, keyB64),
      throwsFormatException,
    );
  });

  test('CloudApiClient.fetchAuthMe silently updates EndpointManager.remoteBaseUrl from LAN', () async {
    final em = EndpointManager(
      localBaseUrl: 'http://192.168.137.1:8000',
      remoteBaseUrl: 'https://old-tunnel.trycloudflare.com',
      expectedServerId: 'srv-lan-1',
    );
    final api = CloudApiClient(
      apiToken: 'tok_lan',
      endpointManager: em,
    );
    api.savedServerId = 'srv-lan-1';
    api.debugSetHttpClient(MockClient((req) async {
      if (req.url.path == '/api/ping') {
        return http.Response(
          jsonEncode({'ok': true, 'auth_required': true, 'server_id': 'srv-lan-1'}),
          200,
        );
      }
      if (req.url.path == '/api/auth/me') {
        return http.Response(
          jsonEncode({
            'device_id': 5,
            'device_name': 'My Phone',
            'role': 'admin',
            'profile_id': 1,
            'profile_name': 'Owner',
            'avatar_color': '#4F46E5',
            'is_owner': true,
            'server_id': 'srv-lan-1',
            'active_remote_url': 'https://fresh-tunnel-456.trycloudflare.com',
            'sync_pointer_url': 'https://gist.githubusercontent.com/u/g1/raw/nodecloud_route.json',
            'sync_key': 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=',
          }),
          200,
        );
      }
      return http.Response('{}', 404);
    }));

    await api.fetchAuthMe();
    expect(em.remoteBaseUrl, 'https://fresh-tunnel-456.trycloudflare.com');
    expect(em.syncPointerUrl, 'https://gist.githubusercontent.com/u/g1/raw/nodecloud_route.json');
    expect(em.syncKey, 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=');
    em.dispose();
  });

  test('EndpointManager falls back to encrypted sync pointer when LAN and stale remote URL both fail', () async {
    const keyB64 = 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=';
    const pointerUrl = 'https://gist.githubusercontent.com/u/g1/raw/nodecloud_route.json';
    const encryptedEnvelope = <String, dynamic>{
      'v': 1,
      'iv': 'AAECAwQFBgcICQoL',
      'ct': 'PCCkfqiKtn7SNOXnk9NaBfei90fKVHASXRDI5nEGddYvZNyFzK197RDCE4z64gZbgTRCoXilxqhJ8lhGcYfX1NJPtAz-ol8Pf3mbTMOte5hc670HEjwyHN_Hr_tByI29-8hp1tlTAhQ5nJm21va1dl18u-vG',
    };

    var pointerHits = 0;
    var unbindCount = 0;
    var now = DateTime.utc(2026, 12, 28, 12, 0, 0);

    final em = EndpointManager(
      localBaseUrl: 'http://192.168.137.1:8000',
      remoteBaseUrl: 'https://dead-old-tunnel.trycloudflare.com',
      syncPointerUrl: pointerUrl,
      syncKey: keyB64,
      expectedServerId: 'srv-sync-1',
      nowFn: () => now,
      isOnWifiFn: () async => false,
      bindWifiFn: () async => false,
      unbindNetworkFn: () async {
        unbindCount++;
      },
      clientFactory: () => MockClient((req) async {
        final u = req.url.toString();
        if (u.startsWith('http://192.168.137.1:8000')) {
          throw const SocketException('Away from LAN');
        }
        if (u.startsWith('https://dead-old-tunnel.trycloudflare.com')) {
          throw const SocketException('Old quick-tunnel expired');
        }
        if (u == pointerUrl) {
          pointerHits++;
          return http.Response(jsonEncode(encryptedEnvelope), 200);
        }
        if (u == 'https://new-cloud.trycloudflare.com/api/health') {
          return http.Response(
            jsonEncode({'ok': true, 'server_id': 'srv-sync-1'}),
            200,
          );
        }
        return http.Response('not found', 404);
      }),
    );

    final mode = await em.refreshRoute(force: true);
    expect(mode, RouteMode.online);
    expect(em.activeBaseUrl, 'https://new-cloud.trycloudflare.com');
    expect(em.remoteBaseUrl, 'https://new-cloud.trycloudflare.com');
    expect(pointerHits, 1);
    expect(unbindCount, greaterThanOrEqualTo(1));

    // Verify rate-limit cooldown when both routes fail inside 15 seconds
    final emOffline = EndpointManager(
      localBaseUrl: 'http://192.168.137.1:8000',
      remoteBaseUrl: 'https://dead-old.trycloudflare.com',
      syncPointerUrl: pointerUrl,
      syncKey: keyB64,
      expectedServerId: 'srv-other-mismatch',
      nowFn: () => now,
      isOnWifiFn: () async => false,
      unbindNetworkFn: () async {},
      clientFactory: () => MockClient((req) async {
        if (req.url.toString() == pointerUrl) {
          pointerHits++;
          return http.Response(jsonEncode(encryptedEnvelope), 200);
        }
        throw const SocketException('unreachable');
      }),
    );

    expect(await emOffline.refreshRoute(force: true), RouteMode.offline);
    expect(pointerHits, 2);
    // Within 15s -> must NOT re-fetch pointer
    now = now.add(const Duration(seconds: 5));
    expect(await emOffline.refreshRoute(force: true), RouteMode.offline);
    expect(pointerHits, 2);

    em.dispose();
    emOffline.dispose();
  });
}
