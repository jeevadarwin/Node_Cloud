import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'sync_crypto.dart';

enum RouteMode { lan, online, offline }

enum RoutePreference { auto, lanOnly, onlineOnly }

class EndpointManager extends ChangeNotifier {
  static const MethodChannel _networkChannel = MethodChannel(
    'com.nodecloud/network',
  );

  static const _prefLegacyUrl = 'server_base_url';
  static const _prefLocalUrl = 'nodecloud_local_base_url';
  static const _prefRemoteUrl = 'nodecloud_remote_base_url';
  static const _prefSyncPointerUrl = 'nodecloud_sync_pointer_url';
  static const _prefRoutePreference = 'nodecloud_route_preference';
  static const _secureServerIdKey = 'nodecloud_server_id';
  static const _secureCertSha256Key = 'nodecloud_cert_sha256';
  static const _secureSyncKey = 'nodecloud_sync_key';
  static const _secureStorage = FlutterSecureStorage();

  String localBaseUrl;
  String remoteBaseUrl;
  String syncPointerUrl;
  String syncKey;
  String expectedServerId;
  String expectedTlsFingerprint;
  RoutePreference routePreference;

  late String _activeBaseUrl;
  RouteMode _routeMode = RouteMode.lan;
  int? _lastLatencyMs;
  bool _isSwitching = false;
  Future<RouteMode>? _inFlightRefresh;
  Timer? _lanMonitorTimer;
  DateTime? _lastPointerCheckAt;
  bool _channelInitialized = false;

  final http.Client Function()? clientFactory;
  final Future<bool> Function()? isOnWifiFn;
  final Future<bool> Function()? bindWifiFn;
  final Future<void> Function()? unbindNetworkFn;
  final DateTime Function()? nowFn;
  final Duration lanTimeout;
  final Duration onlineTimeout;
  final Duration lanPollInterval;
  final Duration pointerPollCooldown;
  final Duration pointerTimeout;

  EndpointManager({
    String localBaseUrl = '',
    this.remoteBaseUrl = '',
    this.syncPointerUrl = '',
    this.syncKey = '',
    this.expectedServerId = '',
    this.expectedTlsFingerprint = '',
    this.routePreference = RoutePreference.auto,
    this.clientFactory,
    this.isOnWifiFn,
    this.bindWifiFn,
    this.unbindNetworkFn,
    this.nowFn,
    this.lanTimeout = const Duration(milliseconds: 700),
    this.onlineTimeout = const Duration(milliseconds: 2500),
    this.lanPollInterval = const Duration(seconds: 25),
    this.pointerPollCooldown = const Duration(seconds: 15),
    this.pointerTimeout = const Duration(seconds: 4),
  }) : localBaseUrl = _normalizeUrl(localBaseUrl) {
    remoteBaseUrl = _normalizeUrl(remoteBaseUrl);
    syncPointerUrl = syncPointerUrl.trim();
    syncKey = syncKey.trim();
    expectedServerId = expectedServerId.trim();
    expectedTlsFingerprint = expectedTlsFingerprint.trim().toUpperCase();
    if (this.localBaseUrl.isNotEmpty) {
      _activeBaseUrl = this.localBaseUrl;
      _routeMode = RouteMode.lan;
    } else if (remoteBaseUrl.isNotEmpty) {
      _activeBaseUrl = remoteBaseUrl;
      _routeMode = RouteMode.online;
    } else {
      _activeBaseUrl = kIsWeb ? Uri.base.origin : 'https://192.168.1.100:8000';
      _routeMode = kIsWeb ? RouteMode.lan : RouteMode.offline;
    }
  }

  String get activeBaseUrl => _activeBaseUrl;
  RouteMode get routeMode => _routeMode;
  int? get lastLatencyMs => _lastLatencyMs;
  bool get isSwitching => _isSwitching;
  Future<bool> get isWifiAvailable => _isOnWifi();

  bool get canFailover =>
      !kIsWeb &&
      routePreference == RoutePreference.auto &&
      localBaseUrl.isNotEmpty &&
      (remoteBaseUrl.isNotEmpty ||
          (syncPointerUrl.isNotEmpty && syncKey.isNotEmpty));

  static String _normalizeUrl(String url) =>
      url.trim().replaceAll(RegExp(r'/+$'), '');

  static String _usableRemoteUrl(String url) {
    final clean = _normalizeUrl(url);
    final uri = Uri.tryParse(clean);
    if (uri == null ||
        uri.scheme.toLowerCase() != 'https' ||
        uri.host.isEmpty) {
      return '';
    }
    // This is the generic Cloudflare API host, not a quick-tunnel hostname.
    if (uri.host.toLowerCase() == 'api.trycloudflare.com' ||
        uri.host.toLowerCase() == 'trycloudflare.com') {
      return '';
    }
    return clean;
  }

  static RoutePreference parsePreference(String? raw) {
    switch ((raw ?? '').trim().toLowerCase()) {
      case 'lan_only':
        return RoutePreference.lanOnly;
      case 'online_only':
        return RoutePreference.onlineOnly;
      case 'auto':
      default:
        return RoutePreference.auto;
    }
  }

  static String serializePreference(RoutePreference pref) {
    switch (pref) {
      case RoutePreference.lanOnly:
        return 'lan_only';
      case RoutePreference.onlineOnly:
        return 'online_only';
      case RoutePreference.auto:
        return 'auto';
    }
  }

  void attachNativeNetworkListener() {
    if (_channelInitialized || kIsWeb || !Platform.isAndroid) return;
    _channelInitialized = true;
    _networkChannel.setMethodCallHandler((call) async {
      if (call.method == 'onNetworkChanged') {
        unawaited(refreshRoute(force: true));
      }
    });
  }

  void setActiveOverride(String url) {
    final clean = _normalizeUrl(url);
    if (clean.isEmpty) return;
    localBaseUrl = clean;
    _activeBaseUrl = clean;
    notifyListeners();
  }

  Future<void> loadPersisted() async {
    attachNativeNetworkListener();
    final prefs = await SharedPreferences.getInstance();
    final legacy = _normalizeUrl(prefs.getString(_prefLegacyUrl) ?? '');
    final storedLocal = _normalizeUrl(prefs.getString(_prefLocalUrl) ?? '');
    if (kIsWeb && Uri.base.origin.isNotEmpty) {
      // The FastAPI server hosts the Flutter web build at the API origin. A
      // persisted localhost address from a previous review port (for example
      // 8766) belongs to the browser, not necessarily this backend.
      localBaseUrl = _normalizeUrl(Uri.base.origin);
      await prefs.setString(_prefLocalUrl, localBaseUrl);
      await prefs.setString(_prefLegacyUrl, localBaseUrl);
    } else if (storedLocal.isNotEmpty) {
      localBaseUrl = storedLocal;
    } else if (legacy.isNotEmpty) {
      localBaseUrl = legacy;
      await prefs.setString(_prefLocalUrl, legacy);
    } else if (kIsWeb) {
      localBaseUrl = Uri.base.origin;
    }

    remoteBaseUrl = _usableRemoteUrl(prefs.getString(_prefRemoteUrl) ?? '');
    if ((prefs.getString(_prefRemoteUrl) ?? '').trim().isNotEmpty &&
        remoteBaseUrl.isEmpty) {
      await prefs.remove(_prefRemoteUrl);
    }
    syncPointerUrl = (prefs.getString(_prefSyncPointerUrl) ?? '').trim();
    routePreference = parsePreference(prefs.getString(_prefRoutePreference));

    try {
      expectedServerId =
          ((await _secureStorage.read(key: _secureServerIdKey)) ?? '').trim();
      expectedTlsFingerprint =
          ((await _secureStorage.read(key: _secureCertSha256Key)) ?? '')
              .trim()
              .toUpperCase();
      syncKey = ((await _secureStorage.read(key: _secureSyncKey)) ?? '').trim();
    } catch (_) {}

    if (routePreference == RoutePreference.onlineOnly &&
        remoteBaseUrl.isNotEmpty) {
      _activeBaseUrl = remoteBaseUrl;
      _routeMode = RouteMode.online;
    } else if (localBaseUrl.isNotEmpty) {
      _activeBaseUrl = localBaseUrl;
      _routeMode = RouteMode.lan;
    } else if (remoteBaseUrl.isNotEmpty) {
      _activeBaseUrl = remoteBaseUrl;
      _routeMode = RouteMode.online;
    }
    notifyListeners();
  }

  Future<void> saveConfig({
    String? localUrl,
    String? remoteUrl,
    String? pointerUrl,
    String? syncKeyValue,
    RoutePreference? preference,
    String? serverId,
    String? tlsFingerprint,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    if (localUrl != null) {
      localBaseUrl = _normalizeUrl(localUrl);
      await prefs.setString(_prefLocalUrl, localBaseUrl);
      await prefs.setString(_prefLegacyUrl, localBaseUrl);
    }
    if (remoteUrl != null) {
      remoteBaseUrl = _usableRemoteUrl(remoteUrl);
      await prefs.setString(_prefRemoteUrl, remoteBaseUrl);
    }
    if (pointerUrl != null) {
      syncPointerUrl = pointerUrl.trim();
      await prefs.setString(_prefSyncPointerUrl, syncPointerUrl);
    }
    if (syncKeyValue != null) {
      syncKey = syncKeyValue.trim();
      try {
        if (syncKey.isEmpty) {
          await _secureStorage.delete(key: _secureSyncKey);
        } else {
          await _secureStorage.write(key: _secureSyncKey, value: syncKey);
        }
      } catch (_) {}
    }
    if (preference != null) {
      routePreference = preference;
      await prefs.setString(
        _prefRoutePreference,
        serializePreference(routePreference),
      );
    }
    if (serverId != null) {
      expectedServerId = serverId.trim();
    }
    if (tlsFingerprint != null) {
      expectedTlsFingerprint = tlsFingerprint.trim().toUpperCase();
    }

    if (routePreference == RoutePreference.onlineOnly &&
        remoteBaseUrl.isNotEmpty) {
      _activeBaseUrl = remoteBaseUrl;
    } else if (localBaseUrl.isNotEmpty) {
      _activeBaseUrl = localBaseUrl;
    } else if (remoteBaseUrl.isNotEmpty) {
      _activeBaseUrl = remoteBaseUrl;
    }
    notifyListeners();
  }

  /// Silently updates remoteBaseUrl / sync pointer when /api/auth/me reports them over LAN.
  Future<bool> updateRemoteFromLanSync(
    String activeRemoteUrl, {
    String? pointerUrl,
    String? syncKeyValue,
  }) async {
    final cleanRemote = _normalizeUrl(activeRemoteUrl);
    final validRemote = _usableRemoteUrl(cleanRemote);
    final cleanPtr = pointerUrl?.trim();
    final validPtr =
        (cleanPtr != null && cleanPtr.toLowerCase().startsWith('https://'))
        ? cleanPtr
        : null;
    final cleanKey = syncKeyValue?.trim();

    final remoteChanged =
        validRemote.isNotEmpty && validRemote != remoteBaseUrl;
    final ptrChanged =
        validPtr != null && validPtr.isNotEmpty && validPtr != syncPointerUrl;
    final keyChanged =
        cleanKey != null && cleanKey.isNotEmpty && cleanKey != syncKey;
    if (!remoteChanged && !ptrChanged && !keyChanged) return false;

    await saveConfig(
      remoteUrl: remoteChanged ? validRemote : null,
      pointerUrl: ptrChanged ? validPtr : null,
      syncKeyValue: keyChanged ? cleanKey : null,
    );
    return remoteChanged;
  }

  Future<({bool ok, int latencyMs, String discoveredUrl})>
  _tryDiscoverFromSyncPointer() async {
    if (syncPointerUrl.isEmpty || syncKey.isEmpty) {
      return (ok: false, latencyMs: 0, discoveredUrl: '');
    }
    final now = (nowFn ?? DateTime.now)();
    if (_lastPointerCheckAt != null &&
        now.difference(_lastPointerCheckAt!) < pointerPollCooldown) {
      return (ok: false, latencyMs: 0, discoveredUrl: '');
    }
    _lastPointerCheckAt = now;

    await _unbindNetwork();
    final client = _makeProbeClient();
    try {
      final res = await client
          .get(Uri.parse(syncPointerUrl))
          .timeout(pointerTimeout);
      if (res.statusCode != 200) {
        return (ok: false, latencyMs: 0, discoveredUrl: '');
      }
      final rawEnv = jsonDecode(res.body);
      if (rawEnv is! Map<String, dynamic>) {
        return (ok: false, latencyMs: 0, discoveredUrl: '');
      }
      final decrypted = SyncCrypto.decryptJsonEnvelope(rawEnv, syncKey);
      final payloadSid = (decrypted['server_id'] as String? ?? '').trim();
      if (expectedServerId.isNotEmpty && payloadSid != expectedServerId) {
        return (ok: false, latencyMs: 0, discoveredUrl: '');
      }
      final nextUrl = _normalizeUrl((decrypted['remote_url'] as String? ?? ''));
      if (!nextUrl.toLowerCase().startsWith('https://')) {
        return (ok: false, latencyMs: 0, discoveredUrl: '');
      }
      final health = await _probeHealth(nextUrl, onlineTimeout);
      if (!health.ok) {
        return (ok: false, latencyMs: 0, discoveredUrl: '');
      }
      await saveConfig(remoteUrl: nextUrl);
      return (ok: true, latencyMs: health.latencyMs, discoveredUrl: nextUrl);
    } catch (_) {
      return (ok: false, latencyMs: 0, discoveredUrl: '');
    } finally {
      client.close();
    }
  }

  Future<bool> _isOnWifi() async {
    if (isOnWifiFn != null) return isOnWifiFn!();
    if (kIsWeb || !Platform.isAndroid) return true;
    try {
      final res = await _networkChannel.invokeMethod<bool>('isOnWifi');
      return res == true;
    } catch (_) {
      return true;
    }
  }

  Future<bool> _bindWifi() async {
    if (bindWifiFn != null) return bindWifiFn!();
    if (kIsWeb || !Platform.isAndroid) return true;
    try {
      final res = await _networkChannel.invokeMethod<bool>('bindProcessToWifi');
      return res == true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _unbindNetwork() async {
    if (unbindNetworkFn != null) {
      await unbindNetworkFn!();
      return;
    }
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _networkChannel.invokeMethod<bool>('unbindProcessNetwork');
    } catch (_) {}
  }

  http.Client _makeProbeClient() {
    if (clientFactory != null) return clientFactory!();
    if (kIsWeb) return http.Client();
    final io = HttpClient();
    io.badCertificateCallback = (X509Certificate cert, String host, int port) {
      final expected = expectedTlsFingerprint.trim().toUpperCase();
      if (expected.isEmpty) return false;
      final actual = sha256.convert(cert.der).toString().toUpperCase();
      return actual == expected;
    };
    return IOClient(io);
  }

  Future<({bool ok, int latencyMs})> _probeHealth(
    String base,
    Duration timeout,
  ) async {
    if (base.isEmpty) return (ok: false, latencyMs: 0);
    final client = _makeProbeClient();
    final sw = Stopwatch()..start();
    try {
      final res = await client
          .get(Uri.parse('$base/api/health'))
          .timeout(timeout);
      sw.stop();
      if (res.statusCode != 200) {
        return (ok: false, latencyMs: sw.elapsedMilliseconds);
      }
      final body = jsonDecode(res.body);
      if (body is! Map || body['ok'] != true) {
        return (ok: false, latencyMs: sw.elapsedMilliseconds);
      }
      final sid = (body['server_id'] as String? ?? '').trim();
      if (expectedServerId.isNotEmpty && sid != expectedServerId) {
        return (ok: false, latencyMs: sw.elapsedMilliseconds);
      }
      return (ok: true, latencyMs: sw.elapsedMilliseconds);
    } catch (_) {
      return (ok: false, latencyMs: sw.elapsedMilliseconds);
    } finally {
      client.close();
    }
  }

  Future<RouteMode> refreshRoute({bool force = false}) {
    final existing = _inFlightRefresh;
    if (existing != null && !force) {
      return existing;
    }
    if (existing != null && force) {
      return existing;
    }
    final fut = _doRefreshRoute().whenComplete(() {
      _inFlightRefresh = null;
    });
    _inFlightRefresh = fut;
    return fut;
  }

  Future<RouteMode> _doRefreshRoute() async {
    if (kIsWeb) {
      _activeBaseUrl = Uri.base.origin;
      final probe = await _probeHealth(_activeBaseUrl, onlineTimeout);
      _routeMode = probe.ok ? RouteMode.lan : RouteMode.offline;
      _lastLatencyMs = probe.ok ? probe.latencyMs : null;
      notifyListeners();
      return _routeMode;
    }

    _isSwitching = true;
    notifyListeners();

    try {
      if (routePreference == RoutePreference.onlineOnly &&
          (remoteBaseUrl.isNotEmpty ||
              (syncPointerUrl.isNotEmpty && syncKey.isNotEmpty))) {
        await _unbindNetwork();
        if (remoteBaseUrl.isNotEmpty) {
          final probe = await _probeHealth(remoteBaseUrl, onlineTimeout);
          if (probe.ok) {
            _activeBaseUrl = remoteBaseUrl;
            _routeMode = RouteMode.online;
            _lastLatencyMs = probe.latencyMs;
            return _routeMode;
          }
        }
        final synced = await _tryDiscoverFromSyncPointer();
        if (synced.ok) {
          _activeBaseUrl = synced.discoveredUrl;
          _routeMode = RouteMode.online;
          _lastLatencyMs = synced.latencyMs;
          return _routeMode;
        }
        if (remoteBaseUrl.isNotEmpty) {
          _activeBaseUrl = remoteBaseUrl;
        }
        _routeMode = RouteMode.offline;
        _lastLatencyMs = null;
        return _routeMode;
      }

      // Auto or LAN Only: try LAN when localBaseUrl is configured
      final wifiAvailable = await _isOnWifi();
      final shouldTryLan =
          localBaseUrl.isNotEmpty &&
          (wifiAvailable ||
              routePreference == RoutePreference.lanOnly ||
              remoteBaseUrl.isEmpty);

      if (shouldTryLan) {
        if (wifiAvailable) {
          await _bindWifi();
        }
        final lanProbe = await _probeHealth(localBaseUrl, lanTimeout);
        if (lanProbe.ok) {
          _activeBaseUrl = localBaseUrl;
          _routeMode = RouteMode.lan;
          _lastLatencyMs = lanProbe.latencyMs;
          return _routeMode;
        }
        if (wifiAvailable) {
          await _unbindNetwork();
        }
      }

      if (routePreference == RoutePreference.auto &&
          (remoteBaseUrl.isNotEmpty ||
              (syncPointerUrl.isNotEmpty && syncKey.isNotEmpty))) {
        await _unbindNetwork();
        if (remoteBaseUrl.isNotEmpty) {
          final onlineProbe = await _probeHealth(remoteBaseUrl, onlineTimeout);
          if (onlineProbe.ok) {
            _activeBaseUrl = remoteBaseUrl;
            _routeMode = RouteMode.online;
            _lastLatencyMs = onlineProbe.latencyMs;
            return _routeMode;
          }
        }
        final synced = await _tryDiscoverFromSyncPointer();
        if (synced.ok) {
          _activeBaseUrl = synced.discoveredUrl;
          _routeMode = RouteMode.online;
          _lastLatencyMs = synced.latencyMs;
          return _routeMode;
        }
      }

      _routeMode = RouteMode.offline;
      _lastLatencyMs = null;
      return _routeMode;
    } finally {
      _isSwitching = false;
      _syncLanMonitorTimer();
      notifyListeners();
    }
  }

  void _syncLanMonitorTimer() {
    final shouldMonitor =
        !kIsWeb &&
        _routeMode == RouteMode.online &&
        routePreference == RoutePreference.auto &&
        localBaseUrl.isNotEmpty;
    if (!shouldMonitor) {
      _lanMonitorTimer?.cancel();
      _lanMonitorTimer = null;
      return;
    }
    _lanMonitorTimer ??= Timer.periodic(lanPollInterval, (_) {
      unawaited(probeLanReturnOnce());
    });
  }

  /// Silently checks if localBaseUrl is reachable when on Wi-Fi while in Online mode.
  Future<bool> probeLanReturnOnce() async {
    if (_routeMode != RouteMode.online ||
        routePreference != RoutePreference.auto ||
        localBaseUrl.isEmpty) {
      return false;
    }
    final onWifi = await _isOnWifi();
    if (!onWifi) return false;
    await _bindWifi();
    final lanProbe = await _probeHealth(localBaseUrl, lanTimeout);
    if (lanProbe.ok) {
      _activeBaseUrl = localBaseUrl;
      _routeMode = RouteMode.lan;
      _lastLatencyMs = lanProbe.latencyMs;
      _syncLanMonitorTimer();
      notifyListeners();
      return true;
    }
    // Keep cellular/internet route healthy when hotspot/LAN is unreachable
    await _unbindNetwork();
    return false;
  }

  @override
  void dispose() {
    _lanMonitorTimer?.cancel();
    _lanMonitorTimer = null;
    super.dispose();
  }
}
