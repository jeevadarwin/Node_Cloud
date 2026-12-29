import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:local_cloud_app/services/api_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('getAuthenticatedBytes attaches X-API-Key, deduplicates concurrent fetches, and caches bytes', () async {
    int networkCalls = 0;
    String? seenApiKey;
    final sampleBytes = Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10]);

    final client = CloudApiClient(baseUrl: 'http://127.0.0.1:8000', apiToken: 'tok_abc_123');
    client.debugSetHttpClient(MockClient((req) async {
      networkCalls++;
      seenApiKey = req.headers['X-API-Key'];
      await Future<void>.delayed(const Duration(milliseconds: 10));
      return http.Response.bytes(sampleBytes, 200);
    }));

    final url = 'http://127.0.0.1:8000/api/music/cover/42';
    // Fire two concurrent requests for the same URL -> only 1 HTTP call
    final results = await Future.wait<Uint8List?>([
      client.getAuthenticatedBytes(url),
      client.getAuthenticatedBytes(url),
    ]);
    expect(seenApiKey, 'tok_abc_123');
    expect(networkCalls, 1);
    expect(results[0], sampleBytes);
    expect(results[1], sampleBytes);

    // Subsequent fetch hits memory LRU cache -> still 1 HTTP call
    final cached = await client.getAuthenticatedBytes(url);
    expect(cached, sampleBytes);
    expect(networkCalls, 1);
  });

  test('getAuthenticatedBytes halts cleanly when 401 trips auth circuit breaker', () async {
    int calls = 0;
    final client = CloudApiClient(baseUrl: 'http://127.0.0.1:8000', apiToken: 'bad_token');
    client.debugSetHttpClient(MockClient((req) async {
      calls++;
      return http.Response('{"detail": "Unauthorized"}', 401);
    }));

    // First 401 trips circuit breaker (_authSuspended = true) immediately
    for (int i = 0; i < 3; i++) {
      final res = await client.getAuthenticatedBytes('http://127.0.0.1:8000/api/books/${i + 1}/cover');
      expect(res, isNull);
    }
    expect(calls, 1);
    expect(client.isAuthSuspended, isTrue);

    // Subsequent image fetches do not hit the network while suspended
    final blocked = await client.getAuthenticatedBytes('http://127.0.0.1:8000/api/books/99/cover');
    expect(blocked, isNull);
    expect(calls, 1);
  });
}
