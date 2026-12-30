import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:local_cloud_app/services/api_client.dart';
import 'package:local_cloud_app/services/endpoint_manager.dart';
import 'package:local_cloud_app/services/tailcat_bridge.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<File> makeUploadFile() async {
    final dir = await Directory.systemTemp.createTemp('nodecloud_upload_test_');
    final file = File('${dir.path}/tiny.bin');
    await file.writeAsBytes(<int>[1, 2, 3, 4]);
    return file;
  }

  void configureDevice(CloudApiClient api, List<Uint8List> signedPayloads) {
    api.apiToken = 'test-device-token';
    api.deviceId = 42;
    api.hardwareKeyRegistered = true;
    api.savedServerId = '';
    api.debugSignPayloadFn = (_, payload) async {
      signedPayloads.add(Uint8List.fromList(payload));
      return Uint8List.fromList(List<int>.filled(64, signedPayloads.length));
    };
  }

  test('multipart upload carries streaming ECDSA proof headers', () async {
    final file = await makeUploadFile();
    addTearDown(() async => file.parent.delete(recursive: true));
    final seen = <http.BaseRequest>[];
    final api = CloudApiClient(baseUrl: 'http://127.0.0.1:8000');
    final payloads = <Uint8List>[];
    configureDevice(api, payloads);
    api.debugSetHttpClient(
      MockClient((request) async {
        seen.add(request);
        return http.Response('ok', 200);
      }),
    );

    await api.uploadFilePaths('drive', '', <String>[file.path]);
    final uploadRequest = seen.singleWhere(
      (request) => request.url.path == '/api/upload',
    );
    expect(uploadRequest.headers['X-API-Key'], 'test-device-token');
    expect(uploadRequest.headers['X-Device-Id'], '42');
    expect(uploadRequest.headers['X-Auth-Timestamp'], isNotEmpty);
    expect(uploadRequest.headers['X-Auth-Nonce'], isNotEmpty);
    expect(uploadRequest.headers['X-Auth-Signature'], isNotEmpty);
    expect(uploadRequest.headers['X-Auth-Body-SHA256'], 'STREAMING_MULTIPART');
    expect(payloads, hasLength(1));
    expect(utf8.decode(payloads.single), contains('STREAMING_MULTIPART'));
  });

  test(
    'missing signature response does not suspend token auth or emit re-pair',
    () async {
      final file = await makeUploadFile();
      addTearDown(() async => file.parent.delete(recursive: true));
      final api = CloudApiClient(baseUrl: 'http://127.0.0.1:8000');
      final payloads = <Uint8List>[];
      configureDevice(api, payloads);
      api.debugSetHttpClient(
        MockClient(
          (_) async => http.Response(
            jsonEncode(<String, String>{'reason': 'missing_signature'}),
            401,
          ),
        ),
      );
      final authEvents = <String>[];
      final sub = api.authRequiredStream.listen(authEvents.add);
      addTearDown(sub.cancel);

      await expectLater(
        api.uploadFilePaths('drive', '', <String>[file.path]),
        throwsA(isA<RequestSignatureException>()),
      );
      await Future<void>.delayed(Duration.zero);
      expect(api.isAuthSuspended, isFalse);
      expect(authEvents, isEmpty);
    },
  );

  test('multipart failover rebuilds the request stream and re-signs', () async {
    final file = await makeUploadFile();
    addTearDown(() async => file.parent.delete(recursive: true));
    final signedPayloads = <Uint8List>[];
    final forwarder = MockTailcatForwarder(port: 43206);
    final endpointManager = EndpointManager(
      localBaseUrl: 'http://lan.invalid:8000',
      tailcatForwarder: forwarder,
      isOnWifiFn: () async => false,
      clientFactory: () => MockClient((request) async {
        if (request.url.host == '127.0.0.1' && request.url.port == 43206) {
          return http.Response(jsonEncode(<String, Object>{'ok': true}), 200);
        }
        return http.Response('offline', 503);
      }),
    );
    await endpointManager.saveConfig(tailcatAddressValue: 'tcUPLOAD11111111111111111111111111111111111');
    final api = CloudApiClient(endpointManager: endpointManager);
    configureDevice(api, signedPayloads);
    final requests = <http.BaseRequest>[];
    api.debugSetHttpClient(
      MockClient((request) async {
        requests.add(request);
        if (requests.length == 1) {
          throw const SocketException('LAN route dropped');
        }
        return http.Response('ok', 200);
      }),
    );

    await api.uploadFilePaths('drive', '', <String>[file.path]);
    expect(requests, hasLength(2));
    expect(requests.map((request) => request.url.host), <String>[
      'lan.invalid',
      '127.0.0.1',
    ]);
    expect(signedPayloads, hasLength(2));
    expect(signedPayloads[0], isNot(signedPayloads[1]));
    expect(
      requests[0].headers['X-Auth-Nonce'],
      isNot(requests[1].headers['X-Auth-Nonce']),
    );
  });

  test('chunk upload signs raw bytes and retries on a new route with fresh signature', () async {
    final signedPayloads = <Uint8List>[];
    final forwarder = MockTailcatForwarder(port: 43207);
    final endpointManager = EndpointManager(
      localBaseUrl: 'http://lan.invalid:8000',
      tailcatForwarder: forwarder,
      isOnWifiFn: () async => false,
      clientFactory: () => MockClient((request) async {
        if (request.url.host == '127.0.0.1' && request.url.port == 43207) {
          return http.Response(jsonEncode(<String, Object>{'ok': true}), 200);
        }
        return http.Response('offline', 503);
      }),
    );
    await endpointManager.saveConfig(tailcatAddressValue: 'tcUPLOAD22222222222222222222222222222222222');
    final api = CloudApiClient(endpointManager: endpointManager);
    configureDevice(api, signedPayloads);
    var uploadCalls = 0;
    final urls = <Uri>[];
    final requests = <http.BaseRequest>[];
    api.debugSetHttpClient(
      MockClient((request) async {
        requests.add(request);
        urls.add(request.url);
        uploadCalls++;
        if (uploadCalls == 1) throw const SocketException('LAN route dropped');
        return http.Response(
          jsonEncode(<String, Object>{'upload_id': 'u1', 'received_bytes': 4}),
          200,
        );
      }),
    );

    final result = await api.sendResumableChunk('u1', 0, <int>[1, 2, 3, 4]);
    expect(result['received_bytes'], 4);
    expect(urls.map((uri) => uri.host), <String>[
      'lan.invalid',
      '127.0.0.1',
    ]);
    expect(requests, hasLength(2));
    for (final request in requests) {
      expect(request.headers['X-Device-Id'], '42');
      expect(request.headers['X-Auth-Timestamp'], isNotEmpty);
      expect(request.headers['X-Auth-Nonce'], isNotEmpty);
      expect(request.headers['X-Auth-Signature'], isNotEmpty);
    }
    expect(
      requests[0].headers['X-Auth-Nonce'],
      isNot(requests[1].headers['X-Auth-Nonce']),
    );
    expect(signedPayloads, hasLength(2));
    expect(signedPayloads[0], isNot(signedPayloads[1]));
  });

  test(
    'timestamp_expired adjusts from Date and retries once with a new signature',
    () async {
      final api = CloudApiClient(baseUrl: 'http://127.0.0.1:8000');
      final payloads = <Uint8List>[];
      configureDevice(api, payloads);
      var calls = 0;
      api.debugSetHttpClient(
        MockClient((_) async {
          calls++;
          if (calls == 1) {
            return http.Response(
              jsonEncode(<String, String>{'reason': 'timestamp_expired'}),
              401,
              headers: <String, String>{
                'date': HttpDate.format(DateTime.now().toUtc()),
              },
            );
          }
          return http.Response(jsonEncode(<String, Object>{'ok': true}), 200);
        }),
      );

      final result = await api.sendResumableChunk('u1', 0, <int>[4, 3, 2, 1]);
      expect(result['ok'], isTrue);
      expect(calls, 2);
      expect(payloads, hasLength(2));
      expect(payloads[0], isNot(payloads[1]));
      expect(api.isAuthSuspended, isFalse);
    },
  );

  test('wifi_only transfer policy blocks cellular upload failover', () async {
    final endpointManager = EndpointManager(
      localBaseUrl: 'http://lan.invalid:8000',
      remoteBaseUrl: 'https://remote.invalid',
      isOnWifiFn: () async => false,
      clientFactory: () => MockClient((request) async {
        if (request.url.host == 'remote.invalid') {
          return http.Response(jsonEncode(<String, Object>{'ok': true}), 200);
        }
        return http.Response('offline', 503);
      }),
    );
    final api = CloudApiClient(endpointManager: endpointManager)
      ..uploadWifiOnly = true;
    configureDevice(api, <Uint8List>[]);
    var calls = 0;
    api.debugSetHttpClient(
      MockClient((_) async {
        calls++;
        throw const SocketException('Wi-Fi unavailable');
      }),
    );

    await expectLater(
      api.sendResumableChunk('u1', 0, <int>[1]),
      throwsA(isA<SocketException>()),
    );
    expect(calls, 1);
    expect(endpointManager.activeBaseUrl, 'http://lan.invalid:8000');
  });
}
