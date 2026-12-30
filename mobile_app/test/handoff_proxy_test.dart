import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:local_cloud_app/services/api_client.dart';
import 'package:local_cloud_app/services/endpoint_manager.dart';
import 'package:local_cloud_app/services/tailcat_bridge.dart';
import 'package:local_cloud_app/services/transfer_queue.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _DirectHttpOverrides extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('loopback proxy Range request fails over transparently from dead local server to live remote server', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final payload = Uint8List.fromList(List<int>.generate(4096, (i) => i % 251));

      // Acquire a guaranteed closed/dead port on loopback
      final deadSock = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final deadPort = deadSock.port;
      await deadSock.close(force: true);

      String? seenRange;
      String? seenApiKey;
      final remoteServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      remoteServer.listen((HttpRequest req) async {
        if (req.uri.path == '/api/health') {
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({'ok': true, 'server_id': 'srv-handoff-1'}));
          await req.response.close();
          return;
        }
        if (req.uri.path == '/api/stream') {
          seenRange = req.headers.value(HttpHeaders.rangeHeader);
          seenApiKey = req.headers.value('X-API-Key');
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set(HttpHeaders.contentTypeHeader, 'audio/mpeg');
          req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
          req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes 1024-2047/4096');
          final slice = payload.sublist(1024, 2048);
          req.response.headers.contentLength = slice.length;
          req.response.add(slice);
          await req.response.close();
          return;
        }
        if (req.uri.path == '/api/videos/7/transcode/master.m3u8') {
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.set(HttpHeaders.contentTypeHeader, 'application/vnd.apple.mpegurl');
          req.response.write('#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2500000\nv0_index.m3u8\n');
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });

      final forwarder = MockTailcatForwarder(port: remoteServer.port);
      final em = EndpointManager(
        localBaseUrl: 'http://127.0.0.1:$deadPort',
        tailcatForwarder: forwarder,
        expectedServerId: 'srv-handoff-1',
        lanTimeout: const Duration(milliseconds: 250),
        onlineTimeout: const Duration(milliseconds: 1000),
        isOnWifiFn: () async => true,
        bindWifiFn: () async => true,
        unbindNetworkFn: () async {},
        clientFactory: () => http.Client(),
      );
      await em.saveConfig(tailcatAddressValue: 'tcHANDOFF1111111111111111111111111111111111');
      final api = CloudApiClient(apiToken: 'tok_proxy_test', endpointManager: em);
      api.debugSetHttpClient(http.Client());

      try {
        final proxyUrl = await api.resolvePlayableStreamUrl(api.streamUrl('HDD_1', 'track.mp3'));
        final parsedProxy = Uri.parse(proxyUrl);
        expect(parsedProxy.host, '127.0.0.1');
        expect(parsedProxy.path, '/proxy');
        expect(parsedProxy.queryParameters['p'], '/api/stream?drive=HDD_1&path=track.mp3');

        final rawClient = http.Client();
        try {
          final req = http.Request('GET', parsedProxy);
          req.headers[HttpHeaders.rangeHeader] = 'bytes=1024-2047';
          final streamed = await rawClient.send(req);
          final body = await streamed.stream.toBytes();

          expect(streamed.statusCode, 206);
          expect(streamed.headers['content-range'], 'bytes 1024-2047/4096');
          expect(body, payload.sublist(1024, 2048));
          expect(seenRange, 'bytes=1024-2047');
          expect(seenApiKey, 'tok_proxy_test');
          expect(em.routeMode, RouteMode.online);
          expect(em.activeBaseUrl, 'http://127.0.0.1:${remoteServer.port}');

          // Verify HLS playlists rewrite child URIs through relative loopback proxy
          final m3u8ProxyUrl = await api.resolvePlayableStreamUrl('/api/videos/7/transcode/master.m3u8');
          final m3u8Resp = await rawClient.get(Uri.parse(m3u8ProxyUrl));
          expect(m3u8Resp.statusCode, 200);
          expect(
            m3u8Resp.body,
            contains('/proxy?p=%2Fapi%2Fvideos%2F7%2Ftranscode%2Fv0_index.m3u8'),
          );

          // Verify persistent http.Client reuse across multiple proxied Range requests
          final initialClient = api.httpClient;
          final r2 = http.Request('GET', parsedProxy);
          r2.headers[HttpHeaders.rangeHeader] = 'bytes=1024-2047';
          final s2 = await rawClient.send(r2);
          final b2 = await s2.stream.toBytes();
          expect(s2.statusCode, 206);
          expect(b2, payload.sublist(1024, 2048));
          expect(identical(api.httpClient, initialClient), isTrue);
        } finally {
          rawClient.close();
        }
      } finally {
        await api.tlsProxy.stop();
        await remoteServer.close(force: true);
        em.dispose();
      }
    }, _DirectHttpOverrides());
  });

  test('TransferQueueService clears backoff timer and resumes immediately when EndpointManager recovers route', () async {
    final tempDir = await Directory.systemTemp.createTemp('handoff_tq_');
    final sampleFile = File('${tempDir.path}/sample.bin')
      ..writeAsBytesSync(List<int>.filled(4096, 65));

    bool remoteUp = false;
    final uploadedHosts = <String>[];
    final forwarder = MockTailcatForwarder(port: 43208);

    final em = EndpointManager(
      localBaseUrl: 'https://192.168.137.1:8000',
      tailcatForwarder: forwarder,
      expectedTlsFingerprint: 'AA' * 32,
      expectedServerId: 'srv-1',
      lanPollInterval: const Duration(hours: 1),
      isOnWifiFn: () async => true,
      bindWifiFn: () async => true,
      unbindNetworkFn: () async {},
      clientFactory: () => MockClient((req) async {
        if (req.url.host == '192.168.137.1') {
          throw const SocketException('Hotspot offline');
        }
        if (req.url.host == '127.0.0.1' && req.url.port == 43208 && remoteUp) {
          return http.Response(jsonEncode({'ok': true, 'server_id': 'srv-1'}), 200);
        }
        throw const SocketException('Remote not ready yet');
      }),
    );
    await em.saveConfig(tailcatAddressValue: 'tcHANDOFF2222222222222222222222222222222222');

    final api = CloudApiClient(apiToken: 'tok_tq', endpointManager: em);
    api.debugSetHttpClient(MockClient((req) async {
      if (req.url.path == '/api/ping') {
        return http.Response(jsonEncode({'ok': true, 'auth_required': true}), 200);
      }
      if (req.url.host == '192.168.137.1') {
        throw const SocketException('Hotspot down');
      }
      if (req.url.host == '127.0.0.1' && req.url.port == 43208) {
        uploadedHosts.add('${req.url.host}:${req.url.port}');
        if (req.url.path == '/api/uploads/init') {
          return http.Response(
            jsonEncode({
              'upload_id': 'up_test_1',
              'chunk_size': 65536,
              'received_bytes': 0,
              'already_exists': false,
            }),
            200,
          );
        }
        if (req.url.path.endsWith('/chunk')) {
          return http.Response(
            jsonEncode({'received_bytes': 1024}),
            200,
          );
        }
        if (req.url.path.endsWith('/complete')) {
          return http.Response(jsonEncode({'ok': true}), 200);
        }
        return http.Response(jsonEncode({'uploaded_count': 1}), 200);
      }
      return http.Response('err', 500);
    }));

    final queue = TransferQueueService(api: api);
    try {
      // Force initial offline state before enqueueing
      await em.refreshRoute(force: true);
      expect(em.routeMode, RouteMode.offline);

      await queue.enqueueFiles(
        drive: 'SSD_A',
        relDir: 'Docs',
        localPaths: [sampleFile.path],
      );
      for (int i = 0; i < 60 && queue.tasks.isNotEmpty && queue.tasks.first.status != 'retrying'; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }

      // Task failed transiently on dead LAN and is sitting in 'retrying' with a 2s+ timer
      expect(queue.tasks, hasLength(1));
      expect(queue.tasks.first.status, 'retrying');
      expect(queue.debugRetryTimerCount, 1);

      // Recover remote route -> TransferQueueService should cancel backoff and upload immediately
      remoteUp = true;
      await em.refreshRoute(force: true);
      expect(em.routeMode, RouteMode.online);

      for (int i = 0; i < 80 && (queue.tasks.isNotEmpty || queue.history.isEmpty); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(queue.debugRetryTimerCount, 0);
      expect(queue.tasks, isEmpty);
      expect(queue.history, hasLength(1));
      expect(queue.history.first.status, 'completed');
      expect(uploadedHosts, contains('127.0.0.1:43208'));
    } finally {
      queue.dispose();
      em.dispose();
      try {
        await tempDir.delete(recursive: true);
      } catch (_) {}
    }
  });

  test('TransferQueueService respects wifi_only policy on cellular route recovery', () async {
    final tempDir = await Directory.systemTemp.createTemp('handoff_tq_wifi_');
    final sampleFile = File('${tempDir.path}/wifi_only.bin')
      ..writeAsBytesSync(List<int>.filled(2048, 66));

    final forwarder = MockTailcatForwarder(port: 43209);
    final em = EndpointManager(
      localBaseUrl: 'https://192.168.137.1:8000',
      tailcatForwarder: forwarder,
      expectedTlsFingerprint: 'AA' * 32,
      expectedServerId: 'srv-1',
      lanPollInterval: const Duration(hours: 1),
      isOnWifiFn: () async => false,
      bindWifiFn: () async => false,
      unbindNetworkFn: () async {},
      clientFactory: () => MockClient((req) async {
        if (req.url.host == '127.0.0.1' && req.url.port == 43209) {
          return http.Response(jsonEncode({'ok': true, 'server_id': 'srv-1'}), 200);
        }
        throw const SocketException('LAN down');
      }),
    );
    await em.saveConfig(tailcatAddressValue: 'tcHANDOFF3333333333333333333333333333333333');

    bool uploadedOverCellular = false;
    final api = CloudApiClient(apiToken: 'tok_wifi', endpointManager: em);
    api.debugSetHttpClient(MockClient((req) async {
      uploadedOverCellular = true;
      return http.Response(jsonEncode({'uploaded_count': 1}), 200);
    }));

    final queue = TransferQueueService(
      api: api,
      debugDeviceStateFn: () async => {'isCharging': true, 'networkType': 'cellular'},
    );
    try {
      await queue.updateSettings(netPolicy: 'wifi_only');
      queue.tasks.add(
        TransferTask(
          id: 't_wifi_1',
          drive: 'SSD_A',
          relDir: 'Photos',
          localPath: sampleFile.path,
          filename: 'wifi_only.bin',
          totalBytes: 2048,
          status: 'retrying',
          retryAttempt: 1,
        ),
      );

      await em.refreshRoute(force: true);
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(em.routeMode, RouteMode.online);
      expect(uploadedOverCellular, isFalse);
      expect(queue.tasks.first.status, 'waitingSchedule');
      expect(queue.scheduleReason, 'Waiting for Wi-Fi');
    } finally {
      queue.dispose();
      em.dispose();
      await tempDir.delete(recursive: true);
    }
  });
}
