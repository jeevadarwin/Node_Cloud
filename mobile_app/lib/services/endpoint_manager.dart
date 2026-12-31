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

import 'tailcat_bridge.dart';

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
  static const _secureTailcatAddressKey = 'nodecloud_tailcat_address';
  static const _secureStorage = FlutterSecureStorage();

  String localBaseUrl;
  String remoteBaseUrl;
  String syncPointerUrl;
  String syncKey;
  String expectedServerId;
  String expectedTlsFingerprint;
  String tailcatAddress;
  int? tailcatLocalPort;
  final TailcatForwarder tailcatForwarder;
  TailcatPathInfo? tailcatPathInfo;
  RoutePreference routePreference;

  late String _activeBaseUrl;
  RouteMode _routeMode = RouteMode.lan;
  int? _lastLatencyMs;
  bool _isSwitching = false;
  bool _probingTailcat = false;
  int _refreshEpoch = 0;
  Future<RouteMode>? _inFlightRefresh;
  Timer? _lanMonitorTimer;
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
    this.tailcatAddress = '',
    TailcatForwarder? tailcatForwarder,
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
  }) : localBaseUrl = _normalizeUrl(localBaseUrl),
       tailcatForwarder = tailcatForwarder ?? createTailcatForwarder() {
    remoteBaseUrl = _normalizeUrl(remoteBaseUrl);
    syncPointerUrl = syncPointerUrl.trim();
    syncKey = syncKey.trim();
    expectedServerId = expectedServerId.trim();
    expectedTlsFingerprint = expectedTlsFingerprint.trim().toUpperCase();
    if (routePreference == RoutePreference.onlineOnly) {
      _activeBaseUrl = onlineBaseUrl;
      _routeMode = onlineBaseUrl.isNotEmpty
          ? RouteMode.online
          : RouteMode.offline;
    } else if (this.localBaseUrl.isNotEmpty) {
      _activeBaseUrl = this.localBaseUrl;
      _routeMode = RouteMode.lan;
    } else {
      _activeBaseUrl = kIsWeb ? Uri.base.origin : 'https://192.168.1.100:8000';
      _routeMode = kIsWeb ? RouteMode.lan : RouteMode.offline;
    }
  }

  String get activeBaseUrl => _activeBaseUrl;
  RouteMode get routeMode => _routeMode;
  bool get isOnlineRoute => _routeMode != RouteMode.offline;
  int? get lastLatencyMs => _lastLatencyMs;
  bool get isSwitching => _isSwitching;
  Future<bool> get isWifiAvailable => _isOnWifi();

  bool get canFailover =>
      !kIsWeb &&
      routePreference == RoutePreference.auto &&
      localBaseUrl.isNotEmpty &&
      onlineBaseUrl.isNotEmpty;

  String get onlineBaseUrl => tailcatLocalPort != null
      ? '${expectedTlsFingerprint.trim().isNotEmpty ? 'https' : 'http'}://127.0.0.1:$tailcatLocalPort'
      : '';

  Future<TailcatPathInfo> refreshTailcatPathInfo() async {
    if (tailcatLocalPort == null || !tailcatForwarder.available) {
      tailcatPathInfo = const TailcatPathInfo(running: false, path: 'offline');
      return tailcatPathInfo!;
    }
    try {
      tailcatPathInfo = await tailcatForwarder.getPathInfo();
    } catch (_) {
      tailcatPathInfo = const TailcatPathInfo(running: true, path: 'relay');
    }
    return tailcatPathInfo!;
  }

  int _serverPortFromLocalUrl() => Uri.tryParse(localBaseUrl)?.port ?? 8000;

  static String _normalizeUrl(String url) =>
      url.trim().replaceAll(RegExp(r'/+$'), '');

  /// Returns true when [url] points to an RFC1918 private LAN/hotspot,
  /// link-local, mDNS `.local`, or loopback host suitable for local probing
  /// even when Android reports cellular/Mobile Hotspot rather than Wi-Fi client mode.
  static bool isPrivateLanUrl(String url) {
    final uri = Uri.tryParse(_normalizeUrl(url));
    if (uri == null || uri.host.isEmpty) return false;
    final host = uri.host.trim().toLowerCase();
    if (host == 'localhost' || host.endsWith('.local')) return true;
    final addr = InternetAddress.tryParse(host);
    if (addr == null || addr.type != InternetAddressType.IPv4) return false;
    final raw = addr.rawAddress;
    final b0 = raw[0];
    final b1 = raw[1];
    if (b0 == 127 || b0 == 10) return true;
    if (b0 == 172 && b1 >= 16 && b1 <= 31) return true;
    if (b0 == 192 && b1 == 168) return true;
    if (b0 == 169 && b1 == 254) return true;
    if (b0 == 100 && b1 >= 64 && b1 <= 127) return true;
    return false;
  }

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
      tailcatAddress =
          ((await _secureStorage.read(key: _secureTailcatAddressKey)) ?? '')
              .trim();
    } catch (_) {}

    if (tailcatAddress.startsWith('tc') && tailcatForwarder.available) {
      tailcatLocalPort = await tailcatForwarder.start(
        tailcatAddress,
        _serverPortFromLocalUrl(),
      );
    }

    if (routePreference == RoutePreference.onlineOnly) {
      _activeBaseUrl = onlineBaseUrl;
      _routeMode = onlineBaseUrl.isNotEmpty
          ? RouteMode.online
          : RouteMode.offline;
    } else if (localBaseUrl.isNotEmpty) {
      _activeBaseUrl = localBaseUrl;
      _routeMode = RouteMode.lan;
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
    String? tailcatAddressValue,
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
    if (tailcatAddressValue != null) {
      final nextAddress = tailcatAddressValue.trim();
      if (nextAddress != tailcatAddress) {
        await tailcatForwarder.stop();
        tailcatAddress = nextAddress;
        tailcatLocalPort = null;
        try {
          if (nextAddress.isEmpty) {
            await _secureStorage.delete(key: _secureTailcatAddressKey);
          } else {
            await _secureStorage.write(
              key: _secureTailcatAddressKey,
              value: nextAddress,
            );
          }
        } catch (_) {}
        if (nextAddress.startsWith('tc') && tailcatForwarder.available) {
          tailcatLocalPort = await tailcatForwarder.start(
            nextAddress,
            _serverPortFromLocalUrl(),
          );
          await refreshTailcatPathInfo();
        } else {
          tailcatPathInfo = null;
        }
      }
    }

    if (routePreference == RoutePreference.onlineOnly) {
      _activeBaseUrl = onlineBaseUrl;
      _routeMode = onlineBaseUrl.isEmpty ? RouteMode.offline : RouteMode.online;
      _lastLatencyMs = null;
    } else if (localBaseUrl.isNotEmpty) {
      _activeBaseUrl = localBaseUrl;
      _routeMode = RouteMode.lan;
    } else {
      _activeBaseUrl = '';
      _routeMode = RouteMode.offline;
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

  Future<void> _ensureTailcatForwarderReady({bool restart = false}) async {
    if (kIsWeb ||
        !tailcatAddress.startsWith('tc') ||
        !tailcatForwarder.available) {
      return;
    }
    final notRunning =
        tailcatLocalPort == null || tailcatForwarder.status == 0;
    if (!restart && !notRunning) {
      return;
    }
    if (restart && !notRunning) {
      try {
        if (await tailcatForwarder.reconnect().timeout(
          const Duration(seconds: 3),
        )) {
          return;
        }
      } catch (_) {}
    }
    if (restart || tailcatForwarder.status == 0) {
      try {
        await tailcatForwarder.stop().timeout(const Duration(seconds: 3));
      } catch (_) {}
    }
    try {
      tailcatLocalPort = await tailcatForwarder
          .start(tailcatAddress, _serverPortFromLocalUrl())
          .timeout(const Duration(seconds: 4));
    } catch (_) {
      tailcatLocalPort = null;
    }
  }

  Future<bool> reconnectTailcat() async {
    if (kIsWeb ||
        !tailcatAddress.startsWith('tc') ||
        !tailcatForwarder.available) {
      return false;
    }
    await _ensureTailcatForwarderReady(restart: true);
    final onlineBase = onlineBaseUrl;
    if (onlineBase.isEmpty) {
      return false;
    }
    final probe = await _probeHealth(onlineBase, onlineTimeout);
    if (probe.ok) {
      _activeBaseUrl = onlineBase;
      _routeMode = RouteMode.online;
      _lastLatencyMs = probe.latencyMs;
      await refreshTailcatPathInfo();
      notifyListeners();
      return true;
    }
    return false;
  }

  Future<RouteMode> refreshRouteOnResume() {
    final shouldForceReconnect =
        routeMode == RouteMode.offline &&
        routePreference != RoutePreference.lanOnly;
    return refreshRoute(force: shouldForceReconnect);
  }

  Future<RouteMode> refreshRoute({bool force = false}) {
    final existing = _inFlightRefresh;
    // Allow forced refreshes (and Auto-mode LAN recovery) to preempt a slow
    // in-flight Tailcat dial/restart rather than stalling behind it.
    if (existing != null && !(force && _probingTailcat)) {
      return existing;
    }
    final epoch = ++_refreshEpoch;
    late final Future<RouteMode> fut;
    fut = _doRefreshRoute(force: force, epoch: epoch).whenComplete(() {
      if (identical(_inFlightRefresh, fut)) {
        _inFlightRefresh = null;
      }
    });
    _inFlightRefresh = fut;
    return fut;
  }

  Future<RouteMode> _doRefreshRoute({
    bool force = false,
    int? epoch,
  }) async {
    final myEpoch = epoch ?? ++_refreshEpoch;
    bool isStale() => myEpoch != _refreshEpoch;

    if (kIsWeb) {
      _activeBaseUrl = Uri.base.origin;
      final probe = await _probeHealth(_activeBaseUrl, onlineTimeout);
      if (isStale()) return _routeMode;
      _routeMode = probe.ok ? RouteMode.lan : RouteMode.offline;
      _lastLatencyMs = probe.ok ? probe.latencyMs : null;
      notifyListeners();
      return _routeMode;
    }

    _isSwitching = true;
    notifyListeners();

    try {
      if (routePreference == RoutePreference.onlineOnly) {
        await _unbindNetwork();
        _probingTailcat = true;
        try {
          await _ensureTailcatForwarderReady();
          if (isStale()) return _routeMode;
          var onlineBase = onlineBaseUrl;
          if (onlineBase.isNotEmpty) {
            final probe = await _probeHealth(onlineBase, onlineTimeout);
            if (isStale()) return _routeMode;
            if (probe.ok) {
              _activeBaseUrl = onlineBase;
              _routeMode = RouteMode.online;
              _lastLatencyMs = probe.latencyMs;
              await refreshTailcatPathInfo();
              return _routeMode;
            }
            if (tailcatAddress.startsWith('tc') && tailcatForwarder.available) {
              await _ensureTailcatForwarderReady(restart: true);
              if (isStale()) return _routeMode;
              onlineBase = onlineBaseUrl;
              if (onlineBase.isNotEmpty) {
                final retryProbe = await _probeHealth(onlineBase, onlineTimeout);
                if (isStale()) return _routeMode;
                if (retryProbe.ok) {
                  _activeBaseUrl = onlineBase;
                  _routeMode = RouteMode.online;
                  _lastLatencyMs = retryProbe.latencyMs;
                  await refreshTailcatPathInfo();
                  return _routeMode;
                }
              }
            }
          }
        } finally {
          _probingTailcat = false;
        }
        if (isStale()) return _routeMode;
        if (onlineBaseUrl.isNotEmpty) {
          _activeBaseUrl = onlineBaseUrl;
        } else {
          _activeBaseUrl = '';
        }
        _routeMode = RouteMode.offline;
        _lastLatencyMs = null;
        return _routeMode;
      }

      // Auto or LAN Only: probe localBaseUrl when on Wi-Fi OR when it is a
      // private/hotspot LAN address (Mobile Hotspot reports cellular, not Wi-Fi).
      final wifiAvailable = await _isOnWifi();
      final shouldTryLan =
          localBaseUrl.isNotEmpty &&
          (wifiAvailable ||
              isPrivateLanUrl(localBaseUrl) ||
              routePreference == RoutePreference.lanOnly ||
              tailcatAddress.isEmpty);

      if (shouldTryLan) {
        if (wifiAvailable) {
          await _bindWifi();
        }
        final lanProbe = await _probeHealth(localBaseUrl, lanTimeout);
        if (isStale()) return _routeMode;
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
          (onlineBaseUrl.isNotEmpty || tailcatAddress.startsWith('tc'))) {
        await _unbindNetwork();
        _probingTailcat = true;
        try {
          await _ensureTailcatForwarderReady();
          if (isStale()) return _routeMode;
          var onlineBase = onlineBaseUrl;
          if (onlineBase.isNotEmpty) {
            final onlineProbe = await _probeHealth(onlineBase, onlineTimeout);
            if (isStale()) return _routeMode;
            if (onlineProbe.ok) {
              _activeBaseUrl = onlineBase;
              _routeMode = RouteMode.online;
              _lastLatencyMs = onlineProbe.latencyMs;
              await refreshTailcatPathInfo();
              return _routeMode;
            }
            if (tailcatAddress.startsWith('tc') && tailcatForwarder.available) {
              await _ensureTailcatForwarderReady(restart: true);
              if (isStale()) return _routeMode;
              onlineBase = onlineBaseUrl;
              if (onlineBase.isNotEmpty) {
                final retryProbe = await _probeHealth(onlineBase, onlineTimeout);
                if (isStale()) return _routeMode;
                if (retryProbe.ok) {
                  _activeBaseUrl = onlineBase;
                  _routeMode = RouteMode.online;
                  _lastLatencyMs = retryProbe.latencyMs;
                  await refreshTailcatPathInfo();
                  return _routeMode;
                }
              }
            }
          }
        } finally {
          _probingTailcat = false;
        }
      }

      if (isStale()) return _routeMode;
      _routeMode = RouteMode.offline;
      _lastLatencyMs = null;
      return _routeMode;
    } finally {
      if (!isStale()) {
        _isSwitching = false;
        _syncLanMonitorTimer();
        notifyListeners();
      }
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
    unawaited(tailcatForwarder.stop());
    super.dispose();
  }
}
