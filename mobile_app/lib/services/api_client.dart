import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io'
    show
        Directory,
        File,
        HttpClient,
        HttpException,
        InternetAddressType,
        HttpDate,
        HandshakeException,
        NetworkInterface,
        Platform,
        Socket,
        SocketException,
        X509Certificate;
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter/painting.dart' show PaintingBinding;
import 'package:flutter/services.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'bandwidth_limiter.dart';
import 'endpoint_manager.dart';
import 'pairing_token.dart';
import 'local_tls_proxy.dart';

class InsufficientStorageException implements Exception {
  final String drive;
  final int requiredBytes;
  final int availableBytes;
  final String message;
  InsufficientStorageException({
    required this.drive,
    required this.requiredBytes,
    required this.availableBytes,
    required this.message,
  });
  @override
  String toString() => message;
}

class HashMismatchException implements Exception {
  final String expected;
  final String actual;
  final String message;
  HashMismatchException({
    required this.expected,
    required this.actual,
    this.message = 'SHA-256 checksum mismatch',
  });
  @override
  String toString() => message;
}

class DocRevisionConflictException implements Exception {
  final String currentRevision;
  final String currentContent;
  final String message;
  DocRevisionConflictException({
    required this.currentRevision,
    required this.currentContent,
    this.message = 'Document was modified on the server.',
  });
  @override
  String toString() => message;
}

class HttpStatusException implements Exception {
  final int statusCode;
  final String message;
  HttpStatusException(this.statusCode, this.message);
  @override
  String toString() => message;
}

class UnauthorizedException implements Exception {
  final String message;
  final bool expired;
  UnauthorizedException([
    this.message = 'Unauthorized: invalid or missing API token',
    this.expired = false,
  ]);
  @override
  String toString() => message;
}

class RequestSignatureException implements Exception {
  final String reason;
  RequestSignatureException(this.reason);
  @override
  String toString() => 'Request signature rejected: $reason';
}

class RequestTimestampExpiredException implements Exception {
  @override
  String toString() => 'Request timestamp expired';
}

class InsufficientRoleException implements Exception {
  final String message;
  InsufficientRoleException([
    this.message = 'This device role does not allow that action',
  ]);
  @override
  String toString() => message;
}

class ServerIdentityMismatchException implements Exception {
  final String expectedServerId;
  final String actualServerId;
  final String serverName;
  ServerIdentityMismatchException({
    required this.expectedServerId,
    required this.actualServerId,
    this.serverName = 'Unknown Server',
  });
  @override
  String toString() =>
      'Server Identity Mismatch: expected $expectedServerId, got $actualServerId ($serverName)';
}

class FileConflictException implements Exception {
  final String path;
  final int existingSize;
  final String reason;
  final String message;

  FileConflictException({
    required this.path,
    required this.existingSize,
    this.reason = 'file_exists',
    this.message = 'File already exists',
  });

  @override
  String toString() => '$message ($path)';
}

class CloudApiClient {
  static const _legacyTokenPrefKey = 'server_api_token';
  static const _secureTokenKey = 'nodecloud_api_token';
  static const _secureServerIdKey = 'nodecloud_server_id';
  static const _secureRoleKey = 'nodecloud_device_role';
  static const _secureCertSha256Key = 'nodecloud_cert_sha256';
  static const _deviceIdPrefKey = 'nodecloud_device_id';
  static const _profileIdPrefKey = 'nodecloud_profile_id';
  static const _profileNamePrefKey = 'nodecloud_profile_name';
  static const _profileColorPrefKey = 'nodecloud_profile_color';
  static const _profileIsOwnerPrefKey = 'nodecloud_profile_is_owner';
  static const int _defaultThumbCacheLimitBytes = 500 * 1024 * 1024;
  static const _secureStorage = FlutterSecureStorage();
  static const MethodChannel _keystoreChannel = MethodChannel(
    'com.nodecloud/keystore',
  );

  final EndpointManager endpointManager;
  String get baseUrl => endpointManager.activeBaseUrl;
  set baseUrl(String value) => endpointManager.setActiveOverride(value);

  String apiToken = '';
  Map<String, String> _cachedAuthHeaders = const {};
  String savedServerId = '';
  String savedCertSha256 = '';
  String deviceRole = 'admin';
  String deviceName = '';
  int? deviceId;
  bool hardwareKeyRegistered = false;
  int profileId = 1;
  String profileName = 'Owner';
  String avatarColor = '#4F46E5';
  bool isOwner = true;
  String? tokenExpiresAt;
  bool? serverAuthRequired;
  final Set<String> failedThumbUrls = {};
  bool _identityVerifiedForSession = false;
  bool _authSuspended = false;
  int _serverClockOffsetMs = 0;
  bool uploadWifiOnly = false;
  final StreamController<String> _authRequiredCtrl =
      StreamController<String>.broadcast();
  Future<void>? _renewInFlight;
  Future<void>? _keyRegInFlight;

  bool get isAuthSuspended => _authSuspended;
  Stream<String> get authRequiredStream => _authRequiredCtrl.stream;

  void resetAuthSuspension() {
    _authSuspended = false;
  }

  http.Client? _httpClient;
  http.Client? _mediaHttpClient;
  bool _hasCustomDebugClient = false;
  CacheManager? _pinnedCacheManager;
  final LocalTlsProxy _tlsProxy = LocalTlsProxy();
  Future<Uint8List?> Function(String alias, Uint8List payload)?
  debugSignPayloadFn;

  static const int _maxMemImageEntries = 180;
  static const int _maxMemImageBytes = 40 * 1024 * 1024;
  final LinkedHashMap<String, Uint8List> _memImageCache = LinkedHashMap();
  int _curMemImageBytes = 0;
  final Map<String, Future<Uint8List?>> _inFlightImageRequests = {};

  Uint8List? peekAuthenticatedBytes(String url) {
    final hit = _memImageCache.remove(url);
    if (hit != null) {
      _memImageCache[url] = hit;
    }
    return hit;
  }

  void _storeMemImageBytes(String url, Uint8List bytes) {
    if (bytes.length > _maxMemImageBytes) return;
    final old = _memImageCache.remove(url);
    if (old != null) _curMemImageBytes -= old.length;
    while (_memImageCache.isNotEmpty &&
        (_memImageCache.length >= _maxMemImageEntries ||
            _curMemImageBytes + bytes.length > _maxMemImageBytes)) {
      final oldestKey = _memImageCache.keys.first;
      final removed = _memImageCache.remove(oldestKey);
      if (removed != null) _curMemImageBytes -= removed.length;
    }
    _memImageCache[url] = bytes;
    _curMemImageBytes += bytes.length;
  }

  void clearMemoryImageCache() {
    _memImageCache.clear();
    _curMemImageBytes = 0;
    _inFlightImageRequests.clear();
  }

  Future<Uint8List?> getAuthenticatedBytes(String url) {
    if (url.isEmpty || _authSuspended || failedThumbUrls.contains(url)) {
      return Future.value(null);
    }
    final cached = peekAuthenticatedBytes(url);
    if (cached != null) return Future.value(cached);
    final inflight = _inFlightImageRequests[url];
    if (inflight != null) return inflight;

    final fut =
        () async {
          try {
            final res = await _get(
              Uri.parse(url),
              timeout: const Duration(seconds: 20),
            );
            if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
              _storeMemImageBytes(url, res.bodyBytes);
              return res.bodyBytes;
            }
            if (res.statusCode == 404) {
              failedThumbUrls.add(url);
            }
          } catch (_) {}
          return null;
        }().whenComplete(() {
          _inFlightImageRequests.remove(url);
        });
    _inFlightImageRequests[url] = fut;
    return fut;
  }

  /// Dedicated HTTP pool for interactive API requests and /api/health probes.
  http.Client get httpClient => _httpClient ??= _buildPinnedClient();

  /// Separate HTTP pool for media streaming, LocalTlsProxy byte-range forwarding,
  /// audio prefetching, and thumbnail downloads so heavy media traffic never starves probes.
  http.Client get mediaHttpClient {
    if (_mediaHttpClient != null) return _mediaHttpClient!;
    if (_hasCustomDebugClient && _httpClient != null) return _httpClient!;
    return _mediaHttpClient ??= _buildPinnedClient();
  }

  void debugSetHttpClient(http.Client client) {
    _httpClient = client;
    _hasCustomDebugClient = true;
  }

  @visibleForTesting
  void debugSetMediaHttpClient(http.Client client) {
    _mediaHttpClient = client;
  }

  CacheManager get pinnedCacheManager => _pinnedCacheManager ??= CacheManager(
    Config(
      'nodecloud_pinned_media_cache',
      stalePeriod: const Duration(days: 7),
      maxNrOfCacheObjects: 2000,
      fileService: SignedHttpFileService(this),
    ),
  );

  @visibleForTesting
  SignedHttpFileService createSignedFileService({int maxConcurrent = 3}) =>
      SignedHttpFileService(this, maxConcurrent: maxConcurrent);

  http.Client _buildPinnedClient() {
    if (kIsWeb) return http.Client();
    final io = HttpClient()
      ..idleTimeout = const Duration(seconds: 45)
      ..connectionTimeout = const Duration(seconds: 10)
      ..maxConnectionsPerHost = 6;
    io.badCertificateCallback = (X509Certificate cert, String host, int port) {
      final expected = savedCertSha256.trim().toUpperCase();
      if (expected.isEmpty) return false;
      final actual = sha256.convert(cert.der).toString().toUpperCase();
      return actual == expected;
    };
    return IOClient(io);
  }

  void _configureTlsProxy() {
    _tlsProxy.configure(
      clientProvider: () => mediaHttpClient,
      headersProvider: () => authHeaders,
      baseUrlProvider: () => baseUrl,
      signedHeadersProvider: (method, uri) => _buildSignedHeaders(method, uri),
      failoverRefreshFn: () async {
        if (!endpointManager.canFailover) return false;
        final prev = baseUrl;
        await endpointManager.refreshRoute();
        return baseUrl.isNotEmpty && baseUrl != prev;
      },
    );
  }

  LocalTlsProxy get tlsProxy => _tlsProxy;

  void _rebuildPinnedClient() {
    _httpClient?.close();
    _httpClient = null;
    _mediaHttpClient?.close();
    _mediaHttpClient = null;
    _hasCustomDebugClient = false;
    _pinnedCacheManager = null;
    _configureTlsProxy();
  }

  bool get isReadOnly => deviceRole == 'read_only';
  bool get isUploadOnly => deviceRole == 'upload_only';
  bool get isAdmin => deviceRole == 'admin';

  CloudApiClient({
    String? baseUrl,
    String? apiToken,
    EndpointManager? endpointManager,
  }) : endpointManager =
           endpointManager ??
           EndpointManager(
             localBaseUrl:
                 baseUrl ??
                 (kIsWeb ? Uri.base.origin : 'https://192.168.1.100:8000'),
           ),
       apiToken = apiToken ?? '';

  Future<void> loadSavedUrl() async {
    await endpointManager.loadPersisted();
    final prefs = await SharedPreferences.getInstance();

    // Migrate any legacy plaintext token out of SharedPreferences into secure storage
    final legacyToken = (prefs.getString(_legacyTokenPrefKey) ?? '').trim();
    if (legacyToken.isNotEmpty) {
      try {
        await _secureStorage.write(key: _secureTokenKey, value: legacyToken);
      } catch (_) {}
      await prefs.remove(_legacyTokenPrefKey);
      apiToken = legacyToken;
    } else {
      try {
        apiToken = ((await _secureStorage.read(key: _secureTokenKey)) ?? '')
            .trim();
      } catch (_) {
        // Fallback safely when running in unit tests without platform channels
      }
    }

    try {
      savedServerId =
          ((await _secureStorage.read(key: _secureServerIdKey)) ?? '').trim();
      savedCertSha256 =
          ((await _secureStorage.read(key: _secureCertSha256Key)) ?? '')
              .trim()
              .toUpperCase();
      final r = ((await _secureStorage.read(key: _secureRoleKey)) ?? '').trim();
      if (r.isNotEmpty) deviceRole = r;
    } catch (_) {}
    deviceId = prefs.getInt(_deviceIdPrefKey);
    if (deviceId != null) {
      hardwareKeyRegistered =
          prefs.getBool(_hwKeyPrefKey(savedServerId, deviceId!)) ?? false;
    }
    profileId = prefs.getInt(_profileIdPrefKey) ?? 1;
    profileName = prefs.getString(_profileNamePrefKey) ?? 'Owner';
    avatarColor = prefs.getString(_profileColorPrefKey) ?? '#4F46E5';
    isOwner = prefs.getBool(_profileIsOwnerPrefKey) ?? true;
    await endpointManager.saveConfig(
      serverId: savedServerId,
      tlsFingerprint: savedCertSha256,
    );
    _rebuildPinnedClient();
    if (!kIsWeb) {
      _configureTlsProxy();
      await _tlsProxy.ensureStarted();
    }
  }

  String _hwKeyPrefKey(String serverId, int devId) =>
      'nodecloud_hw_key_reg_${serverId.isEmpty ? "default" : serverId}_$devId';

  String _keystoreAlias(String serverId, int devId) =>
      'nodecloud_device_${serverId.isEmpty ? "default" : serverId}_$devId';

  Future<void> saveUrl(String url, {bool refresh = false}) async {
    final clean = url.trim().replaceAll(RegExp(r'/+$'), '');
    if (clean != baseUrl) {
      _identityVerifiedForSession = false;
      _authSuspended = false;
      failedThumbUrls.clear();
    }
    await endpointManager.saveConfig(localUrl: clean);
    if (refresh) {
      await endpointManager.refreshRoute(force: true);
    }
  }

  Future<void> saveToken(String token) async {
    apiToken = token.trim();
    _identityVerifiedForSession = false;
    _authSuspended = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_legacyTokenPrefKey);
    } catch (_) {}
    try {
      if (apiToken.isEmpty) {
        await _secureStorage.delete(key: _secureTokenKey);
      } else {
        await _secureStorage.write(key: _secureTokenKey, value: apiToken);
      }
    } catch (_) {}
  }

  Future<void> saveServerId(String serverId) async {
    final clean = serverId.trim();
    if (clean.isNotEmpty &&
        savedServerId.isNotEmpty &&
        clean != savedServerId) {
      await clearLocalProfileCaches();
    }
    savedServerId = clean;
    await endpointManager.saveConfig(serverId: savedServerId);
    try {
      if (savedServerId.isEmpty) {
        await _secureStorage.delete(key: _secureServerIdKey);
      } else {
        await _secureStorage.write(
          key: _secureServerIdKey,
          value: savedServerId,
        );
      }
    } catch (_) {}
  }

  Future<void> saveDeviceRole(String role) async {
    deviceRole = role.trim().isEmpty ? 'admin' : role.trim();
    try {
      await _secureStorage.write(key: _secureRoleKey, value: deviceRole);
    } catch (_) {}
  }

  Future<void> saveCertSha256(String sha) async {
    savedCertSha256 = sha.trim().toUpperCase();
    await endpointManager.saveConfig(tlsFingerprint: savedCertSha256);
    _rebuildPinnedClient();
    try {
      if (savedCertSha256.isEmpty) {
        await _secureStorage.delete(key: _secureCertSha256Key);
      } else {
        await _secureStorage.write(
          key: _secureCertSha256Key,
          value: savedCertSha256,
        );
      }
    } catch (_) {}
  }

  Future<void> _saveProfileMeta({
    required int id,
    required String name,
    required String color,
    required bool owner,
  }) async {
    final changed = id > 0 && profileId > 0 && id != profileId;
    profileId = id > 0 ? id : 1;
    profileName = name.trim().isNotEmpty ? name.trim() : 'Owner';
    avatarColor = color.trim().isNotEmpty ? color.trim() : '#4F46E5';
    isOwner = owner;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_profileIdPrefKey, profileId);
      await prefs.setString(_profileNamePrefKey, profileName);
      await prefs.setString(_profileColorPrefKey, avatarColor);
      await prefs.setBool(_profileIsOwnerPrefKey, isOwner);
    } catch (_) {}
    if (changed) {
      await clearLocalProfileCaches();
    }
  }

  Future<void> applyPairing({
    required String url,
    String remoteUrl = '',
    String syncPointerUrl = '',
    String syncKey = '',
    required String token,
    String serverId = '',
    String role = 'admin',
    String device = '',
    String certSha256 = '',
    int? profileId,
    String profileName = '',
    String tailcatAddress = '',
    int? pairedDeviceId,
  }) async {
    // A re-pair must retire the old native connection before the new secrets
    // are stored, so a failed/new pairing cannot keep a stale endpoint alive.
    await endpointManager.tailcatForwarder.stop();
    await endpointManager.saveConfig(tailcatAddressValue: '');
    final serverChanged =
        serverId.isNotEmpty &&
        savedServerId.isNotEmpty &&
        serverId != savedServerId;
    final profileChanged =
        profileId != null &&
        profileId > 0 &&
        this.profileId > 0 &&
        profileId != this.profileId;
    if (serverChanged || profileChanged) {
      await clearLocalProfileCaches();
    }
    deviceId = null;
    hardwareKeyRegistered = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_deviceIdPrefKey);
    } catch (_) {}
    var normalizedUrl = url.trim();
    if (certSha256.trim().isNotEmpty &&
        normalizedUrl.toLowerCase().startsWith('http://')) {
      final parsed = Uri.tryParse(normalizedUrl);
      if (parsed != null && parsed.hasAuthority) {
        normalizedUrl = parsed.replace(scheme: 'https').toString();
      }
    }
    await saveCertSha256(certSha256);
    await endpointManager.saveConfig(
      localUrl: normalizedUrl,
      remoteUrl: remoteUrl,
      pointerUrl: syncPointerUrl.isNotEmpty ? syncPointerUrl : null,
      syncKeyValue: syncKey.isNotEmpty ? syncKey : null,
      serverId: serverId,
      tlsFingerprint: certSha256,
      tailcatAddressValue: tailcatAddress,
    );
    await saveToken(token);
    if (serverId.isNotEmpty) {
      await saveServerId(serverId);
    } else {
      await saveServerId('');
    }
    if (pairedDeviceId != null && pairedDeviceId > 0) {
      deviceId = pairedDeviceId;
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setInt(_deviceIdPrefKey, pairedDeviceId);
        hardwareKeyRegistered =
            prefs.getBool(_hwKeyPrefKey(savedServerId, pairedDeviceId)) ??
            false;
      } catch (_) {}
    }
    await saveDeviceRole(role);
    if (profileId != null && profileId > 0) {
      await _saveProfileMeta(
        id: profileId,
        name: profileName.isNotEmpty
            ? profileName
            : (profileId == 1 ? 'Owner' : device),
        color: avatarColor,
        owner: profileId == 1,
      );
    }
    deviceName = device;
    _identityVerifiedForSession = false;
    _authSuspended = false;
    await endpointManager.refreshRoute(force: true);
    if (!kIsWeb) {
      _configureTlsProxy();
      await _tlsProxy.ensureStarted();
    }
  }

  Future<void> connectWithPairingToken(String rawInput) async {
    final parsed = PairingTokenParser.parse(rawInput);
    final prevToken = apiToken;
    final prevLocal = endpointManager.localBaseUrl;
    final prevRemote = endpointManager.remoteBaseUrl;
    final prevTailcat = endpointManager.tailcatAddress;
    final prevPointer = endpointManager.syncPointerUrl;
    final prevSyncKey = endpointManager.syncKey;
    final prevServerId = savedServerId;
    final prevCert = savedCertSha256;
    final prevRole = deviceRole;
    final prevDevice = deviceName;
    final prevDeviceId = deviceId;
    final prevKeyReg = hardwareKeyRegistered;

    try {
      await applyPairing(
        url: parsed.localUrl.isNotEmpty ? parsed.localUrl : parsed.remoteUrl,
        remoteUrl: parsed.remoteUrl,
        syncPointerUrl: parsed.syncPointerUrl,
        syncKey: parsed.syncKey,
        token: parsed.token,
        serverId: parsed.serverId,
        certSha256: parsed.tlsFingerprint,
        tailcatAddress: parsed.tailcatAddress,
        pairedDeviceId: parsed.deviceId,
      );
      if (endpointManager.routeMode == RouteMode.offline) {
        throw const PairingTokenException(
          'Could not reach your PC. Make sure Node Cloud is running.',
        );
      }
      await ensureAndRegisterHardwareKey();
      await fetchAuthMe();
    } catch (e) {
      // Roll back to previous saved connection cleanly
      await saveCertSha256(prevCert);
      await endpointManager.saveConfig(
        localUrl: prevLocal,
        remoteUrl: prevRemote,
        pointerUrl: prevPointer.isNotEmpty ? prevPointer : null,
        syncKeyValue: prevSyncKey.isNotEmpty ? prevSyncKey : null,
        serverId: prevServerId,
        tlsFingerprint: prevCert,
        tailcatAddressValue: prevTailcat,
      );
      await saveToken(prevToken);
      await saveServerId(prevServerId);
      await saveDeviceRole(prevRole);
      deviceName = prevDevice;
      deviceId = prevDeviceId;
      hardwareKeyRegistered = prevKeyReg;
      await endpointManager.refreshRoute(force: true);
      if (e is PairingTokenException) rethrow;
      throw const PairingTokenException(
        'Could not reach your PC. Make sure Node Cloud is running.',
      );
    }
  }

  String? toRelativeApiPath(String upstreamUrl) {
    final trimmed = upstreamUrl.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.startsWith('/api/')) return trimmed;
    final uri = Uri.tryParse(trimmed);
    if (uri != null && uri.path.startsWith('/api/')) {
      return uri.hasQuery ? '${uri.path}?${uri.query}' : uri.path;
    }
    return null;
  }

  Future<String> resolvePlayableStreamUrl(String upstreamUrl) async {
    // Browser audio elements cannot reliably attach the API key header.
    // Use a signed URL and retain the drive/path query parameters.
    if (kIsWeb) {
      final uri = Uri.parse(upstreamUrl);
      final base = Uri.parse(baseUrl);
      if (uri.origin == base.origin && uri.path.startsWith('/api/')) {
        return signMediaUrl(uri.path, query: uri.queryParameters);
      }
      return upstreamUrl;
    }
    if (_tlsProxy.isRunning &&
        upstreamUrl.startsWith('http://127.0.0.1:${_tlsProxy.port}/')) {
      return upstreamUrl;
    }
    final relPath = toRelativeApiPath(upstreamUrl);
    if (relPath != null) {
      _configureTlsProxy();
      await _tlsProxy.ensureStarted();
      return _tlsProxy.wrapRelativePath(relPath);
    }
    if (upstreamUrl.startsWith('https://')) {
      _configureTlsProxy();
      await _tlsProxy.ensureStarted();
      return _tlsProxy.wrapUrl(upstreamUrl);
    }
    return upstreamUrl;
  }

  String resolveApiUrl(String rawPath) {
    if (rawPath.startsWith('http://') || rawPath.startsWith('https://')) {
      return rawPath;
    }
    return _mediaUrl(rawPath);
  }

  void resetIdentityVerification() {
    _identityVerifiedForSession = false;
  }

  Future<void> verifyServerIdentity({bool force = false}) async {
    if (apiToken.isEmpty || savedServerId.isEmpty) return;
    if (_identityVerifiedForSession && !force) return;
    final ping = await pingServer();
    if (ping == null) return;
    final actualId = (ping['server_id'] as String? ?? '').trim();
    if (actualId.isNotEmpty && actualId != savedServerId) {
      throw ServerIdentityMismatchException(
        expectedServerId: savedServerId,
        actualServerId: actualId,
        serverName: (ping['server_name'] as String? ?? 'Unknown Server'),
      );
    }
    if (actualId == savedServerId) {
      _identityVerifiedForSession = true;
    }
  }

  Map<String, String> get authHeaders {
    if (apiToken.isEmpty) return const {};
    if (_cachedAuthHeaders['X-API-Key'] != apiToken) {
      _cachedAuthHeaders = Map<String, String>.unmodifiable({
        'X-API-Key': apiToken,
      });
    }
    return _cachedAuthHeaders;
  }

  Map<String, String> _headers([Map<String, String>? extra]) => {
    if (apiToken.isNotEmpty) 'X-API-Key': apiToken,
    ...?extra,
  };

  Future<String?> refreshSignedUrlOnce(String path) async {
    if (_authSuspended || apiToken.isEmpty) return null;
    try {
      final cleanPath = path.startsWith('/') ? path : '/$path';
      final res = await httpClient
          .post(
            _uri('/api/auth/sign'),
            headers: _headers({'Content-Type': 'application/json'}),
            body: jsonEncode({'path': cleanPath, 'ttl_seconds': 1800}),
          )
          .timeout(const Duration(seconds: 6));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final q = (data['query'] as String? ?? '').trim();
        if (q.isNotEmpty) {
          return '$baseUrl$cleanPath?$q';
        }
      } else {
        _checkAuth(res.statusCode, body: res.body);
      }
    } catch (_) {}
    return null;
  }

  void _checkAuth(
    int statusCode, {
    String? body,
    Map<String, String>? headers,
  }) {
    if (statusCode == 401) {
      String reason = 'invalid_token';
      if (body != null && body.isNotEmpty) {
        try {
          final parsed = jsonDecode(body);
          if (parsed is Map && parsed['reason'] is String) {
            reason = parsed['reason'] as String;
          } else if (body.contains('token_expired')) {
            reason = 'token_expired';
          }
        } catch (_) {
          if (body.contains('token_expired')) reason = 'token_expired';
        }
      }
      if (reason == 'timestamp_expired') {
        final date = headers?['date'] ?? headers?['Date'];
        if (date != null) {
          try {
            _serverClockOffsetMs = HttpDate.parse(date)
                .difference(DateTime.now().toUtc())
                .inMilliseconds;
          } catch (_) {}
        }
        throw RequestTimestampExpiredException();
      }
      final tokenFailure = const {
        'invalid_token',
        'expired_token',
        'token_expired',
        'revoked_device',
        'device_revoked',
        'missing_token',
        'missing_credentials',
      }.contains(reason);
      if (!tokenFailure) throw RequestSignatureException(reason);
      final expired = reason == 'expired_token' || reason == 'token_expired';
      if (!_authSuspended) {
        _authSuspended = true;
        if (!_authRequiredCtrl.isClosed) {
          _authRequiredCtrl.add(reason);
        }
      }
      throw UnauthorizedException(
        expired
            ? 'Device token expired. Re-pair from /admin.'
            : reason == 'revoked_device' || reason == 'device_revoked'
            ? 'Device token was revoked. Re-pair from /admin.'
            : 'Unauthorized: invalid or missing API token',
        expired,
      );
    }
    if (statusCode == 403 &&
        body != null &&
        body.contains('insufficient_role')) {
      throw InsufficientRoleException();
    }
  }

  void _handleRenewHeader(Map<String, String> headers) {
    final val =
        headers['x-token-renew-recommended'] ??
        headers['X-Token-Renew-Recommended'];
    if (val == '1' && apiToken.isNotEmpty) {
      _renewInFlight ??= _doRenewToken().whenComplete(() {
        _renewInFlight = null;
      });
    }
  }

  Future<void> _doRenewToken() async {
    try {
      final res = await httpClient
          .post(_uri('/api/auth/renew'), headers: _headers())
          .timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final newToken = (data['token'] as String? ?? '').trim();
        if (newToken.isNotEmpty) {
          await saveToken(newToken);
          _identityVerifiedForSession = true;
          tokenExpiresAt = data['expires_at'] as String?;
        }
      }
    } catch (_) {}
  }

  static String _randomNonceHex() {
    final rng = Random.secure();
    final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  Future<void> ensureAndRegisterHardwareKey() async {
    if (kIsWeb ||
        !Platform.isAndroid ||
        apiToken.isEmpty ||
        deviceId == null ||
        hardwareKeyRegistered) {
      return;
    }
    _keyRegInFlight ??= _doRegisterHardwareKey().whenComplete(() {
      _keyRegInFlight = null;
    });
    return _keyRegInFlight!;
  }

  Future<void> _doRegisterHardwareKey() async {
    final devId = deviceId;
    if (devId == null) return;
    try {
      final alias = _keystoreAlias(savedServerId, devId);
      final pubPem = await _keystoreChannel.invokeMethod<String>(
        'ensureDeviceKeypair',
        {'alias': alias},
      );
      if (pubPem == null || pubPem.trim().isEmpty) return;
      final res = await httpClient
          .post(
            _uri('/api/auth/register-key'),
            headers: _headers({'Content-Type': 'application/json'}),
            body: jsonEncode({'public_key_pem': pubPem}),
          )
          .timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) {
        hardwareKeyRegistered = true;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(_hwKeyPrefKey(savedServerId, devId), true);
      }
    } catch (_) {}
  }

  Future<Map<String, String>> buildSignedHeaders(
    String method,
    Uri uri, {
    Object? body,
    int? streamingMultipartLength,
  }) => _buildSignedHeaders(
    method,
    uri,
    body: body,
    streamingMultipartLength: streamingMultipartLength,
  );

  Future<Map<String, String>> _buildSignedHeaders(
    String method,
    Uri uri, {
    Object? body,
    int? streamingMultipartLength,
  }) async {
    if (debugSignPayloadFn == null &&
        (kIsWeb ||
            !Platform.isAndroid ||
            !hardwareKeyRegistered ||
            deviceId == null)) {
      return const {};
    }
    if (deviceId == null || !hardwareKeyRegistered) {
      return const {};
    }
    try {
      Uint8List bodyBytes;
      if (body == null) {
        bodyBytes = Uint8List(0);
      } else if (body is Uint8List) {
        bodyBytes = body;
      } else if (body is List<int>) {
        bodyBytes = Uint8List.fromList(body);
      } else if (body is String) {
        bodyBytes = Uint8List.fromList(utf8.encode(body));
      } else {
        bodyBytes = Uint8List(0);
      }
      final pathAndQuery = uri.hasQuery ? '${uri.path}?${uri.query}' : uri.path;
      final ts =
          ((DateTime.now().millisecondsSinceEpoch + _serverClockOffsetMs) ~/
                  1000)
              .toString();
      final nonce = _randomNonceHex();
      final canonicalText = streamingMultipartLength == null
          ? '${method.toUpperCase()}\n$pathAndQuery\n$ts\n$nonce\n${sha256.convert(bodyBytes)}'
          : '${method.toUpperCase()}\n$pathAndQuery\n$ts\n$nonce\n$streamingMultipartLength\nSTREAMING_MULTIPART';
      final canonical = Uint8List.fromList(utf8.encode(canonicalText));
      final alias = _keystoreAlias(savedServerId, deviceId!);
      final sigBytes = debugSignPayloadFn != null
          ? await debugSignPayloadFn!(alias, canonical)
          : await _keystoreChannel.invokeMethod<Uint8List>('signPayload', {
              'alias': alias,
              'payload': canonical,
            });
      if (sigBytes == null || sigBytes.isEmpty) return const {};
      return {
        'X-Device-Id': '${deviceId!}',
        'X-Auth-Timestamp': ts,
        'X-Auth-Nonce': nonce,
        'X-Auth-Signature': base64Encode(sigBytes),
        if (streamingMultipartLength != null)
          'X-Auth-Body-SHA256': 'STREAMING_MULTIPART',
      };
    } catch (_) {
      return const {};
    }
  }

  Uri _retargetUri(Uri original) {
    final base = Uri.parse(baseUrl);
    return original.replace(
      scheme: base.scheme,
      host: base.host,
      port: base.port,
    );
  }

  bool _isUploadUri(Uri uri) =>
      uri.path == '/api/upload' ||
      uri.path == '/api/photos/upload' ||
      uri.path == '/api/books/upload' ||
      uri.path.startsWith('/api/uploads/');

  Future<http.Response> _sendRequestWithRetry(
    String method,
    Uri originalUri, {
    Map<String, String>? headers,
    Object? body,
    Duration? timeout,
  }) async {
    var networkRetryUsed = false;
    var timestampRetryUsed = false;
    while (true) {
      final target = _retargetUri(originalUri);
      await verifyServerIdentity();
      final sigHdrs = await _buildSignedHeaders(method, target, body: body);
      try {
        Future<http.Response> send() {
          final reqHeaders = _headers({...sigHdrs, ...?headers});
          late Future<http.Response> request;
          switch (method.toUpperCase()) {
            case 'GET':
              request = httpClient.get(target, headers: reqHeaders);
              break;
            case 'POST':
              request = httpClient.post(
                target,
                headers: reqHeaders,
                body: body,
              );
              break;
            case 'PATCH':
              request = httpClient.patch(
                target,
                headers: reqHeaders,
                body: body,
              );
              break;
            case 'DELETE':
              request = httpClient.delete(target, headers: reqHeaders);
              break;
            default:
              throw ArgumentError.value(
                method,
                'method',
                'Unsupported HTTP method',
              );
          }
          return timeout == null ? request : request.timeout(timeout);
        }

        final res = await send();
        _checkAuth(res.statusCode, body: res.body, headers: res.headers);
        _handleRenewHeader(res.headers);
        return res;
      } on RequestTimestampExpiredException {
        if (timestampRetryUsed) rethrow;
        timestampRetryUsed = true;
      } catch (e) {
        final transportFailure =
            e is SocketException ||
            e is TimeoutException ||
            e is HandshakeException ||
            e is HttpException ||
            e is http.ClientException;
        final mayFailover = _isUploadUri(originalUri)
            ? await _canFailoverUpload()
            : endpointManager.canFailover;
        if (!transportFailure || networkRetryUsed) rethrow;
        if (!mayFailover) {
          await endpointManager.refreshRoute(force: true);
          rethrow;
        }
        final previousBase = baseUrl;
        await endpointManager.refreshRoute(force: true);
        if (baseUrl.isEmpty || baseUrl == previousBase) rethrow;
        networkRetryUsed = true;
      }
    }
  }

  Future<http.Response> _get(Uri uri, {Duration? timeout}) async {
    if (_authSuspended) {
      throw UnauthorizedException(
        'Authentication suspended until re-paired',
        true,
      );
    }
    return _sendRequestWithRetry('GET', uri, timeout: timeout);
  }

  /// Sends a signed GET while leaving the response body streamed to disk.
  /// Large offline media must not be buffered in memory, but still needs the
  /// same timestamp/device signature and failover behavior as normal API GETs.
  Future<http.StreamedResponse> getSignedStream(
    Uri uri, {
    Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 45),
  }) async {
    if (_authSuspended) {
      throw UnauthorizedException(
        'Authentication suspended until re-paired',
        true,
      );
    }
    var networkRetryUsed = false;
    var timestampRetryUsed = false;
    while (true) {
      final target = _retargetUri(uri);
      await verifyServerIdentity();
      final signedHeaders = await _buildSignedHeaders('GET', target);
      final request = http.Request('GET', target)
        ..headers.addAll(_headers({...signedHeaders, ...?headers}));
      late http.StreamedResponse response;
      try {
        response = await httpClient.send(request).timeout(timeout);
      } catch (e) {
        final transportFailure =
            e is SocketException ||
            e is TimeoutException ||
            e is HandshakeException ||
            e is HttpException ||
            e is http.ClientException;
        if (!transportFailure ||
            networkRetryUsed ||
            !endpointManager.canFailover) {
          rethrow;
        }
        final previousBase = baseUrl;
        await endpointManager.refreshRoute(force: true);
        if (baseUrl.isEmpty || baseUrl == previousBase) rethrow;
        networkRetryUsed = true;
        continue;
      }

      if (response.statusCode == 401) {
        final body = await response.stream.bytesToString();
        try {
          _checkAuth(401, body: body, headers: response.headers);
        } on RequestTimestampExpiredException {
          if (timestampRetryUsed) rethrow;
          timestampRetryUsed = true;
          continue;
        }
      }
      _handleRenewHeader(response.headers);
      return response;
    }
  }

  Future<http.Response> _post(
    Uri uri, {
    Map<String, String>? headers,
    Object? body,
  }) async {
    if (_authSuspended) {
      throw UnauthorizedException(
        'Authentication suspended until re-paired',
        true,
      );
    }
    return _sendRequestWithRetry('POST', uri, headers: headers, body: body);
  }

  Future<http.Response> _patch(
    Uri uri, {
    Map<String, String>? headers,
    Object? body,
  }) async {
    if (_authSuspended) {
      throw UnauthorizedException(
        'Authentication suspended until re-paired',
        true,
      );
    }
    return _sendRequestWithRetry('PATCH', uri, headers: headers, body: body);
  }

  Future<http.Response> _delete(Uri uri) async {
    if (_authSuspended) {
      throw UnauthorizedException(
        'Authentication suspended until re-paired',
        true,
      );
    }
    return _sendRequestWithRetry('DELETE', uri);
  }

  Future<Map<String, dynamic>?> pingServer([String? candidate]) async {
    final target = (candidate ?? baseUrl).replaceAll(RegExp(r'/+$'), '');
    try {
      final res = await httpClient
          .get(Uri.parse('$target/api/ping'))
          .timeout(const Duration(milliseconds: 1200));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        if (data['ok'] == true) {
          if (candidate == null || target == baseUrl) {
            serverAuthRequired = data['auth_required'] == true;
          }
          return data;
        }
      }
    } catch (_) {}
    return null;
  }

  Future<bool> _probeServer(String candidate) async {
    final res = await pingServer(candidate);
    return res != null;
  }

  Future<String?> autoDiscoverServer({
    void Function(String status)? onStatus,
  }) async {
    if (kIsWeb) {
      final origin = Uri.base.origin;
      await saveUrl(origin);
      return origin;
    }

    onStatus?.call('Checking current server...');
    if (await _probeServer(baseUrl)) return baseUrl;

    final savedHost = Uri.tryParse(baseUrl)?.host ?? '';
    final preferredOctet = savedHost.split('.').length == 4
        ? int.tryParse(savedHost.split('.').last)
        : null;

    final prefixes = <String>{};
    try {
      final ifaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final iface in ifaces) {
        for (final addr in iface.addresses) {
          final parts = addr.address.split('.');
          if (parts.length == 4) {
            prefixes.add('${parts[0]}.${parts[1]}.${parts[2]}');
          }
        }
      }
    } catch (_) {}

    for (final prefix in prefixes) {
      if (preferredOctet != null &&
          preferredOctet >= 1 &&
          preferredOctet <= 254) {
        onStatus?.call('Probing $prefix.$preferredOctet...');
        final fast = 'https://$prefix.$preferredOctet:8000';
        if (await _probeServer(fast)) {
          await saveUrl(fast);
          return fast;
        }
      }

      onStatus?.call('Scanning $prefix.1–254...');
      final ips = List<String>.generate(254, (i) => '$prefix.${i + 1}');
      for (int i = 0; i < ips.length; i += 42) {
        final batch = ips.sublist(i, (i + 42).clamp(0, ips.length));
        final hits = await Future.wait(
          batch.map((ip) async {
            try {
              final sock = await Socket.connect(
                ip,
                8000,
                timeout: const Duration(milliseconds: 500),
              );
              sock.destroy();
              return ip;
            } catch (_) {
              return null;
            }
          }),
        );
        for (final ip in hits.whereType<String>()) {
          final cand = 'https://$ip:8000';
          if (await _probeServer(cand)) {
            await saveUrl(cand, refresh: true);
            return cand;
          }
        }
      }
    }
    return null;
  }

  Uri _uri(String path, [Map<String, String>? query]) {
    return Uri.parse('$baseUrl$path').replace(queryParameters: query);
  }

  String absoluteUrl(String pathOrRel) {
    if (pathOrRel.startsWith('http://') || pathOrRel.startsWith('https://')) {
      return pathOrRel;
    }
    return '$baseUrl$pathOrRel';
  }

  String _mediaUrl(String path, [Map<String, String>? query]) {
    final q = <String, String>{...?query};
    return _uri(path, q.isEmpty ? null : q).toString();
  }

  Future<String> signMediaUrl(
    String path, {
    Map<String, String>? query,
    int ttlSeconds = 1800,
  }) async {
    final cleanPath = path.startsWith('/') ? path : '/$path';
    final res = await _post(
      _uri('/api/auth/sign'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'path': cleanPath, 'ttl_seconds': ttlSeconds}),
    );
    if (res.statusCode != 200) {
      return _mediaUrl(cleanPath, query);
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    final q = <String, String>{
      ...?query,
      'exp': '${data['exp']}',
      'sig': '${data['sig']}',
    };
    return _uri(cleanPath, q).toString();
  }

  String photoThumbUrl(int id) => _mediaUrl('/api/photos/$id/thumb');
  String photoFullUrl(int id) => _mediaUrl('/api/photos/$id/full');
  String musicCoverUrl(int id) => _mediaUrl('/api/music/cover/$id');
  bool audioBandwidthSaverOnOnline = true;

  bool _shouldUseAudioBandwidthSaver(String path) {
    if (!audioBandwidthSaverOnOnline ||
        endpointManager.routeMode != RouteMode.online) {
      return false;
    }
    final low = path.toLowerCase();
    return low.endsWith('.flac') ||
        low.endsWith('.wav') ||
        low.endsWith('.aiff') ||
        low.endsWith('.aif') ||
        low.endsWith('.alac') ||
        low.endsWith('.ape') ||
        low.endsWith('.wv');
  }

  String streamUrl(String drive, String path, {bool? bandwidthSaver}) {
    final useSaver = bandwidthSaver ?? _shouldUseAudioBandwidthSaver(path);
    return _mediaUrl('/api/stream', {
      'drive': drive,
      'path': path,
      if (useSaver) 'quality': 'saver',
    });
  }

  Future<List<dynamic>> getStorage() async {
    await pingServer();
    final res = await _get(
      _uri('/api/storage'),
      timeout: const Duration(seconds: 6),
    );
    if (res.statusCode != 200) {
      throw Exception('Storage error ${res.statusCode}');
    }
    return (jsonDecode(res.body)['drives'] as List<dynamic>?) ?? [];
  }

  Future<Map<String, dynamic>> getPhotos(
    String drive, {
    bool? favorite,
    bool? archived,
    int? albumId,
    int limit = 60,
    int offset = 0,
  }) async {
    final params = <String, String>{
      'drive': drive,
      'limit': '$limit',
      'offset': '$offset',
    };
    if (favorite == true) params['favorite'] = 'true';
    if (archived == true) params['archived'] = 'true';
    if (albumId != null) params['album_id'] = '$albumId';
    final res = await _get(_uri('/api/photos', params));
    if (res.statusCode != 200) throw Exception('Photos error');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> scanPhotos() async {
    await _post(_uri('/api/photos/scan'));
  }

  Future<List<String>> filterNewPhotos(List<Map<String, dynamic>> items) async {
    try {
      final res = await _post(
        _uri('/api/photos/check_existing'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'items': items}),
      );
      if (res.statusCode == 200) {
        final raw = (jsonDecode(res.body)['new_paths'] as List<dynamic>?) ?? [];
        return raw.map((e) => e.toString()).toList();
      }
    } catch (e) {
      if (e is UnauthorizedException) rethrow;
    }
    return items.map((e) => e['path'].toString()).toList();
  }

  Future<Map<String, dynamic>> checkExistingPhotosV2(
    List<Map<String, dynamic>> items,
  ) async {
    final res = await _post(
      _uri('/api/photos/check_existing'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'items': items}),
    );
    if (res.statusCode != 200) {
      throw Exception('Check existing failed: ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getPhotosTimelineIndex(
    String drive, {
    bool? favorite,
    bool? archived,
    int? albumId,
  }) async {
    final params = <String, String>{'drive': drive};
    if (favorite == true) params['favorite'] = 'true';
    if (archived == true) params['archived'] = 'true';
    if (albumId != null) params['album_id'] = '$albumId';
    final res = await _get(_uri('/api/photos/timeline-index', params));
    if (res.statusCode != 200) {
      throw Exception('Timeline index error ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<bool> togglePhotoFavorite(int id, {bool? value}) async {
    final res = await _post(
      _uri('/api/photos/$id/favorite'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode(value != null ? {'value': value} : {}),
    );
    if (res.statusCode >= 300) throw Exception('Favorite toggle failed');
    return (jsonDecode(res.body)['is_favorite'] as bool?) ?? false;
  }

  Future<bool> togglePhotoArchive(int id, {bool? value}) async {
    final res = await _post(
      _uri('/api/photos/$id/archive'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode(value != null ? {'value': value} : {}),
    );
    if (res.statusCode >= 300) throw Exception('Archive toggle failed');
    return (jsonDecode(res.body)['is_archived'] as bool?) ?? false;
  }

  Future<List<dynamic>> getPhotoAlbums() async {
    final res = await _get(_uri('/api/photos/albums'));
    if (res.statusCode != 200) throw Exception('Albums error');
    return (jsonDecode(res.body)['albums'] as List<dynamic>?) ?? [];
  }

  Future<Map<String, dynamic>> createPhotoAlbum(
    String name,
    List<int> mediaIds,
  ) async {
    final res = await _post(
      _uri('/api/photos/albums'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'name': name, 'media_ids': mediaIds}),
    );
    if (res.statusCode >= 300) throw Exception('Create album failed');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> deletePhotoAlbum(int albumId) async {
    final res = await _delete(_uri('/api/photos/albums/$albumId'));
    if (res.statusCode >= 300) throw Exception('Delete album failed');
  }

  Future<void> addPhotosToAlbum(int albumId, List<int> mediaIds) async {
    final res = await _post(
      _uri('/api/photos/albums/$albumId/items'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'media_ids': mediaIds}),
    );
    if (res.statusCode >= 300) throw Exception('Add to album failed');
  }

  Future<Map<String, dynamic>> getPhotoDetails(int id) async {
    final res = await _get(_uri('/api/photos/$id/details'));
    if (res.statusCode != 200) throw Exception('Details error');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<List<dynamic>> getPhotoMemories() async {
    final res = await _get(_uri('/api/photos/memories'));
    if (res.statusCode != 200) throw Exception('Memories error');
    return (jsonDecode(res.body)['memories'] as List<dynamic>?) ?? [];
  }

  Future<List<dynamic>> getPhotosMap() async {
    final res = await _get(_uri('/api/photos/map'));
    if (res.statusCode != 200) throw Exception('Map error');
    return (jsonDecode(res.body)['items'] as List<dynamic>?) ?? [];
  }

  Future<List<dynamic>> getSimilarPhotos({int maxDistance = 6}) async {
    final res = await _get(
      _uri('/api/photos/similar', {'max_distance': '$maxDistance'}),
    );
    if (res.statusCode != 200) throw Exception('Similar photos error');
    return (jsonDecode(res.body)['groups'] as List<dynamic>?) ?? [];
  }

  Future<int?> deletePhoto(int id) async {
    final res = await _delete(_uri('/api/photos/$id'));
    if (res.statusCode >= 300) throw Exception('Delete failed');
    try {
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      return body['trash_id'] as int?;
    } catch (_) {
      return null;
    }
  }

  Future<int> deletePhotos(List<int> ids) async {
    final res = await _post(
      _uri('/api/photos/delete'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'ids': ids}),
    );
    if (res.statusCode >= 300) throw Exception('Batch delete failed');
    return (jsonDecode(res.body)['deleted_count'] as int?) ?? 0;
  }

  Future<bool> _canFailoverUpload() async {
    if (!endpointManager.canFailover) return false;
    if (uploadWifiOnly && !await endpointManager.isWifiAvailable) return false;
    return true;
  }

  Future<http.StreamedResponse> _sendWithProgress(
    Uri originalUri,
    Future<http.MultipartRequest> Function(Uri target) requestFactory,
    void Function(int sent, int total)? onProgress,
  ) async {
    var networkRetryUsed = false;
    var timestampRetryUsed = false;
    var maxReportedSent = 0;

    Future<http.StreamedResponse> sendOnce(Uri target) async {
      await verifyServerIdentity();
      final req = await requestFactory(target);
      final signed = await _buildSignedHeaders(
        req.method,
        target,
        streamingMultipartLength: req.contentLength,
      );
      req.headers.addAll(
        _headers({...signed, 'X-Auth-Body-SHA256': 'STREAMING_MULTIPART'}),
      );

      late http.StreamedResponse res;
      if (onProgress == null) {
        res = await httpClient.send(req);
      } else {
        final total = req.contentLength;
        final stream = req.finalize();
        final streamedReq = http.StreamedRequest(req.method, target)
          ..headers.addAll(req.headers)
          ..contentLength = total;
        final responseFuture = httpClient.send(streamedReq);
        int sent = 0;
        await for (final chunk in stream) {
          sent += chunk.length;
          streamedReq.sink.add(chunk);
          if (sent > maxReportedSent) {
            maxReportedSent = sent;
            onProgress(maxReportedSent, total);
          }
        }
        await streamedReq.sink.close();
        res = await responseFuture;
      }

      if (res.statusCode == 401) {
        final responseBody = await res.stream.bytesToString();
        _checkAuth(res.statusCode, body: responseBody, headers: res.headers);
      }
      _handleRenewHeader(res.headers);
      return res;
    }

    while (true) {
      final target = _retargetUri(originalUri);
      try {
        return await sendOnce(target);
      } on RequestTimestampExpiredException {
        if (timestampRetryUsed) rethrow;
        timestampRetryUsed = true;
      } catch (e) {
        final transportFailure =
            e is SocketException ||
            e is TimeoutException ||
            e is HandshakeException ||
            e is HttpException ||
            e is http.ClientException;
        if (!transportFailure ||
            networkRetryUsed ||
            !await _canFailoverUpload()) {
          rethrow;
        }
        final previousBase = baseUrl;
        await endpointManager.refreshRoute(force: true);
        if (baseUrl.isEmpty || baseUrl == previousBase) rethrow;
        networkRetryUsed = true;
      }
    }
  }

  Future<Map<String, dynamic>> uploadPhotos(
    String drive,
    List<PlatformFile> files, {
    bool overwrite = false,
    String conflictMode = 'fail',
    void Function(int sent, int total)? onProgress,
  }) async {
    return uploadPhotoPaths(
      drive,
      files.map((f) => f.path).whereType<String>().toList(),
      overwrite: overwrite,
      conflictMode: conflictMode,
      onProgress: onProgress,
    );
  }

  Future<Map<String, dynamic>> uploadPhotoPaths(
    String drive,
    List<String> paths, {
    bool overwrite = false,
    String conflictMode = 'fail',
    String sha256 = '',
    void Function(int sent, int total)? onProgress,
  }) async {
    final uploadUri = _uri('/api/photos/upload');
    final streamed = await _sendWithProgress(uploadUri, (target) async {
      final req = http.MultipartRequest('POST', target);
      req.fields['drive'] = drive;
      if (overwrite) req.fields['overwrite'] = 'true';
      req.fields['conflict_mode'] = conflictMode;
      if (sha256.isNotEmpty) {
        req.fields['sha256'] = sha256;
        req.headers['X-File-SHA256'] = sha256;
      }
      for (final p in paths) {
        req.files.add(await http.MultipartFile.fromPath('files', p));
      }
      return req;
    }, onProgress);
    final body = await streamed.stream.bytesToString();
    if (streamed.statusCode == 409) {
      final err = jsonDecode(body) as Map<String, dynamic>;
      throw FileConflictException(
        path: (err['path'] as String?) ?? paths.first,
        existingSize: (err['existing_size'] as int?) ?? 0,
        reason:
            (err['reason'] as String?) ??
            (err['error'] as String?) ??
            'file_exists',
        message: (err['detail'] as String?) ?? 'File already exists',
      );
    }
    if (streamed.statusCode >= 300) {
      throw Exception('Upload failed: ${streamed.statusCode}');
    }
    return jsonDecode(body) as Map<String, dynamic>;
  }

  Future<List<dynamic>> getFiles(String drive, String path) async {
    final res = await _get(_uri('/api/files', {'drive': drive, 'path': path}));
    if (res.statusCode != 200) throw Exception('Files error');
    return (jsonDecode(res.body)['items'] as List<dynamic>?) ?? [];
  }

  Future<Map<String, dynamic>> getFilesPage(
    String drive,
    String path, {
    int page = 1,
    int limit = 100,
  }) async {
    final res = await _get(
      _uri('/api/files', {
        'drive': drive,
        'path': path,
        'page': '$page',
        'limit': '$limit',
      }),
    );
    if (res.statusCode != 200) {
      throw Exception('Files error (${res.statusCode})');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> mkdir(String drive, String path, String name) async {
    final res = await _post(
      _uri('/api/mkdir'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'drive': drive, 'path': path, 'name': name}),
    );
    if (res.statusCode >= 300) {
      throw Exception(jsonDecode(res.body)['detail'] ?? 'Failed');
    }
  }

  Future<void> uploadFiles(
    String drive,
    String path,
    List<PlatformFile> files, {
    bool overwrite = false,
    String conflictMode = 'fail',
    void Function(int sent, int total)? onProgress,
  }) async {
    await uploadFilePaths(
      drive,
      path,
      files.map((f) => f.path).whereType<String>().toList(),
      overwrite: overwrite,
      conflictMode: conflictMode,
      onProgress: onProgress,
    );
  }

  Future<void> uploadFilePaths(
    String drive,
    String path,
    List<String> paths, {
    bool overwrite = false,
    String conflictMode = 'fail',
    String sha256 = '',
    int? totalBytes,
    void Function(int sent, int total)? onProgress,
  }) async {
    final uploadUri = _uri('/api/upload');
    final streamed = await _sendWithProgress(uploadUri, (target) async {
      final req = http.MultipartRequest('POST', target);
      req.fields['drive'] = drive;
      req.fields['path'] = path;
      if (overwrite) req.fields['overwrite'] = 'true';
      req.fields['conflict_mode'] = conflictMode;
      if (sha256.isNotEmpty) {
        req.fields['sha256'] = sha256;
        req.headers['X-File-SHA256'] = sha256;
      }
      if (totalBytes != null) req.fields['total_bytes'] = '$totalBytes';
      for (final p in paths) {
        req.files.add(await http.MultipartFile.fromPath('files', p));
      }
      return req;
    }, onProgress);
    if (streamed.statusCode == 507) {
      final body = await streamed.stream.bytesToString();
      final err = jsonDecode(body) as Map<String, dynamic>;
      throw InsufficientStorageException(
        drive: (err['drive'] as String?) ?? drive,
        requiredBytes: (err['required_bytes'] as int?) ?? 0,
        availableBytes: (err['available_bytes'] as int?) ?? 0,
        message: (err['detail'] as String?) ?? 'Insufficient storage on server',
      );
    }
    if (streamed.statusCode == 422) {
      final body = await streamed.stream.bytesToString();
      final err = jsonDecode(body) as Map<String, dynamic>;
      throw HashMismatchException(
        expected: (err['expected'] as String?) ?? sha256,
        actual: (err['actual'] as String?) ?? '',
        message: (err['detail'] as String?) ?? 'Checksum mismatch',
      );
    }
    if (streamed.statusCode == 409) {
      final body = await streamed.stream.bytesToString();
      final err = jsonDecode(body) as Map<String, dynamic>;
      throw FileConflictException(
        path: (err['path'] as String?) ?? paths.first,
        existingSize: (err['existing_size'] as int?) ?? 0,
        message: (err['detail'] as String?) ?? 'File already exists',
      );
    }
    if (streamed.statusCode >= 500) {
      throw HttpStatusException(
        streamed.statusCode,
        'Server error (${streamed.statusCode})',
      );
    }
    if (streamed.statusCode >= 300) {
      throw Exception('Upload failed (${streamed.statusCode})');
    }
  }

  Future<void> renameItem(String drive, String path, String newName) async {
    final res = await _post(
      _uri('/api/rename'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'drive': drive, 'path': path, 'new_name': newName}),
    );
    if (res.statusCode >= 300) {
      throw Exception(jsonDecode(res.body)['detail'] ?? 'Rename failed');
    }
  }

  Future<void> moveItem(
    String srcDrive,
    String srcPath,
    String dstDrive,
    String dstPath,
  ) async {
    final res = await _post(
      _uri('/api/move'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'source_drive': srcDrive,
        'source_path': srcPath,
        'dest_drive': dstDrive,
        'dest_path': dstPath,
      }),
    );
    if (res.statusCode >= 300) {
      throw Exception(jsonDecode(res.body)['detail'] ?? 'Move failed');
    }
  }

  Future<int?> deleteItem(String drive, String path) async {
    final res = await _delete(
      _uri('/api/files', {'drive': drive, 'path': path}),
    );
    if (res.statusCode >= 300) throw Exception('Delete failed');
    try {
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      return body['trash_id'] as int?;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>> getProperties(String drive, String path) async {
    final res = await _get(
      _uri('/api/properties', {'drive': drive, 'path': path}),
    );
    if (res.statusCode != 200) throw Exception('Properties error');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getMusicHome(String range) async {
    final res = await _get(_uri('/api/music/home', {'range': range}));
    if (res.statusCode != 200) throw Exception('Music home error');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getMusicLibrary([
    String q = '',
    int limit = 60,
    int offset = 0,
    String? album,
    String? artist,
    String? genre,
  ]) async {
    final params = <String, String>{
      'q': q,
      'limit': '$limit',
      'offset': '$offset',
    };
    if (album != null) params['album'] = album;
    if (artist != null) params['artist'] = artist;
    if (genre != null) params['genre'] = genre;
    final res = await _get(_uri('/api/music/library', params));
    if (res.statusCode != 200) throw Exception('Library error');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<List<dynamic>> getMusicAlbums() async {
    final res = await _get(_uri('/api/music/albums'));
    if (res.statusCode != 200) return [];
    return (jsonDecode(res.body)['albums'] as List<dynamic>?) ?? [];
  }

  Future<List<dynamic>> getMusicArtists() async {
    final res = await _get(_uri('/api/music/artists'));
    if (res.statusCode != 200) return [];
    return (jsonDecode(res.body)['artists'] as List<dynamic>?) ?? [];
  }

  Future<List<dynamic>> getMusicGenres() async {
    final res = await _get(_uri('/api/music/genres'));
    if (res.statusCode != 200) return [];
    return (jsonDecode(res.body)['genres'] as List<dynamic>?) ?? [];
  }

  Future<List<dynamic>> getSmartPlaylists() async {
    final res = await _get(_uri('/api/music/smart-playlists'));
    if (res.statusCode != 200) return [];
    return (jsonDecode(res.body)['smart_playlists'] as List<dynamic>?) ?? [];
  }

  Future<Map<String, dynamic>> getSmartPlaylistDetail(String slug) async {
    final res = await _get(_uri('/api/music/smart-playlists/$slug'));
    if (res.statusCode != 200) throw Exception('Smart playlist error');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getMusicReports({
    String period = 'monthly',
    int? year,
    int? month,
  }) async {
    final params = <String, String>{'period': period};
    if (year != null) params['year'] = '$year';
    if (month != null) params['month'] = '$month';
    final res = await _get(_uri('/api/music/reports', params));
    if (res.statusCode != 200) throw Exception('Reports error');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> scanMusic() async {
    await _post(_uri('/api/music/scan'));
  }

  Future<List<dynamic>> getLyrics(int trackId) async {
    final res = await _get(_uri('/api/music/lyrics/$trackId'));
    if (res.statusCode != 200) return [];
    return (jsonDecode(res.body)['lines'] as List<dynamic>?) ?? [];
  }

  Future<Map<String, dynamic>> getLyricsData(int trackId) async {
    final res = await _get(_uri('/api/music/lyrics/$trackId'));
    if (res.statusCode != 200) {
      return {
        'has_synced': false,
        'lines': [],
        'plain_text': '',
        'offset_ms': 0,
      };
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<int> setLyricsOffset(int trackId, int offsetMs) async {
    final res = await _post(
      _uri('/api/music/lyrics/$trackId/offset'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'offset_ms': offsetMs}),
    );
    if (res.statusCode != 200) throw Exception('Failed to save lyrics offset');
    return (jsonDecode(res.body)['offset_ms'] as num?)?.toInt() ?? offsetMs;
  }

  Future<Map<String, dynamic>> getTrackStats(int trackId) async {
    final res = await _get(_uri('/api/music/stats/$trackId'));
    if (res.statusCode != 200) return {'plays': 0, 'seconds_listened': 0};
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> sendHeartbeat(
    int trackId,
    int secondsDelta,
    bool completed,
  ) async {
    try {
      await _post(
        _uri('/api/music/heartbeat'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'track_id': trackId,
          'seconds_delta': secondsDelta,
          'completed': completed,
        }),
      );
    } catch (_) {}
  }

  Future<List<dynamic>> getPlaylists() async {
    final res = await _get(_uri('/api/playlists'));
    if (res.statusCode != 200) return [];
    return (jsonDecode(res.body)['playlists'] as List<dynamic>?) ?? [];
  }

  Future<List<dynamic>> getMusicFolders() async {
    final res = await _get(_uri('/api/music/folders'));
    if (res.statusCode != 200) return [];
    return (jsonDecode(res.body)['folders'] as List<dynamic>?) ?? [];
  }

  Future<void> savePlaybackState({
    required int? trackId,
    required List<int> queueTrackIds,
    required int currentIndex,
    required int positionMs,
    required bool isPlaying,
    String? deviceName,
  }) async {
    try {
      await _post(
        _uri('/api/music/playback-state'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'track_id': trackId,
          'queue_track_ids': queueTrackIds,
          'current_index': currentIndex,
          'position_ms': positionMs,
          'is_playing': isPlaying,
          if (deviceName != null && deviceName.isNotEmpty)
            'device_name': deviceName,
        }),
      );
    } catch (_) {}
  }

  Future<Map<String, dynamic>?> getPlaybackState() async {
    try {
      final res = await _get(_uri('/api/music/playback-state'));
      if (res.statusCode != 200) return null;
      return jsonDecode(res.body) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  Future<void> createPlaylist(
    String name, [
    List<int> trackIds = const [],
    String? drive,
    String? folder,
  ]) async {
    await _post(
      _uri('/api/playlists'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'name': name,
        'track_ids': trackIds,
        'drive': ?drive,
        'folder': ?folder,
      }),
    );
  }

  Future<void> addToPlaylist(int playlistId, int trackId) async {
    final res = await _post(
      _uri('/api/playlists/$playlistId/add'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'track_id': trackId}),
    );
    if (res.statusCode >= 300) throw Exception('Add to playlist error');
  }

  Future<void> deletePlaylist(int playlistId) async {
    final res = await _delete(_uri('/api/playlists/$playlistId'));
    if (res.statusCode >= 300) throw Exception('Delete playlist error');
  }

  Future<void> deletePlaylists(List<int> ids) async {
    final res = await _post(
      _uri('/api/playlists/delete'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'ids': ids}),
    );
    if (res.statusCode >= 300) throw Exception('Batch delete playlists error');
  }

  Future<void> removeFromPlaylist(int playlistId, int trackId) async {
    final res = await _delete(
      _uri('/api/playlists/$playlistId/tracks/$trackId'),
    );
    if (res.statusCode >= 300) throw Exception('Remove track error');
  }

  // ============================================================================
  // VIDEO STREAMING ENDPOINTS
  // ============================================================================
  String videoThumbnailUrl(int id) => _mediaUrl('/api/videos/$id/thumbnail');
  String videoSubtitleUrl(int id, {String? track}) => _mediaUrl(
    '/api/videos/$id/subtitle',
    (track != null && track.isNotEmpty) ? {'track': track} : null,
  );
  String videoStreamUrl(int id, {bool transcode = false}) => _mediaUrl(
    '/api/videos/$id/stream',
    transcode ? {'transcode': '1'} : null,
  );
  String videoPreviewSpriteUrl(int id) =>
      _mediaUrl('/api/videos/$id/preview-sprite');

  Future<List<dynamic>> getVideoSubtitles(int id) async {
    try {
      final res = await _get(_uri('/api/videos/$id/subtitles'));
      if (res.statusCode != 200) return [];
      return (jsonDecode(res.body)['subtitles'] as List<dynamic>?) ?? [];
    } catch (_) {
      return [];
    }
  }

  Future<Map<String, dynamic>> getVideoPreviewMeta(int id) async {
    try {
      final res = await _get(_uri('/api/videos/$id/preview-meta'));
      if (res.statusCode != 200) return {'status': 'unavailable'};
      return jsonDecode(res.body) as Map<String, dynamic>;
    } catch (_) {
      return {'status': 'unavailable'};
    }
  }

  Future<List<dynamic>> getCastDevices() async {
    final res = await _get(_uri('/api/cast/devices'));
    if (res.statusCode != 200) return [];
    return (jsonDecode(res.body)['devices'] as List<dynamic>?) ?? [];
  }

  Future<void> castPlay(int videoId, String controlUrl, {String? title}) async {
    final res = await _post(
      _uri('/api/cast/play'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'video_id': videoId,
        'control_url': controlUrl,
        'title': ?title,
      }),
    );
    if (res.statusCode != 200) {
      throw Exception('Cast failed (${res.statusCode})');
    }
  }

  Future<void> castControl(
    String controlUrl,
    String command, {
    double seekSeconds = 0.0,
  }) async {
    final res = await _post(
      _uri('/api/cast/control'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'control_url': controlUrl,
        'command': command,
        'seek_seconds': seekSeconds,
      }),
    );
    if (res.statusCode != 200) throw Exception('Cast control failed');
  }

  Future<Map<String, dynamic>> getVideoCastLink(int id) async {
    final res = await _get(_uri('/api/videos/$id/cast-link'));
    if (res.statusCode != 200) throw Exception('Cast link error');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getVideos({
    String category = '',
    String q = '',
    bool includeOffline = false,
    int limit = 60,
    int offset = 0,
  }) async {
    final res = await _get(
      _uri('/api/videos', {
        'category': category,
        'q': q,
        'include_offline': includeOffline ? 'true' : 'false',
        'limit': '$limit',
        'offset': '$offset',
      }),
    );
    if (res.statusCode != 200) throw Exception('Videos error');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<List<dynamic>> getVideoSeries({
    bool includeOffline = true,
    String q = '',
  }) async {
    final res = await _get(
      _uri('/api/videos/series', {
        'include_offline': includeOffline ? 'true' : 'false',
        if (q.isNotEmpty) 'q': q,
      }),
    );
    if (res.statusCode != 200) return [];
    return (jsonDecode(res.body)['series'] as List<dynamic>?) ?? [];
  }

  Future<Map<String, dynamic>> getVideoPlaybackInfo(
    int id, {
    String client = 'mobile',
  }) async {
    final res = await _get(
      _uri('/api/videos/$id/playback-info', {'client': client}),
    );
    if (res.statusCode != 200) throw Exception('Playback info error');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> startVideoTranscode(
    int id, {
    String quality = '720p',
    double startSec = 0.0,
  }) async {
    final res = await _post(
      _uri('/api/videos/$id/transcode/start'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'quality': quality, 'start_sec': startSec}),
    );
    if (res.statusCode == 429) {
      final err = jsonDecode(res.body) as Map<String, dynamic>;
      throw Exception(err['detail'] ?? 'Transcoder is busy');
    }
    if (res.statusCode != 200) {
      throw Exception('Transcode start failed (${res.statusCode})');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> stopVideoTranscode(String sessionId) async {
    if (sessionId.isEmpty) return;
    try {
      await _delete(_uri('/api/videos/transcode/$sessionId'));
    } catch (_) {}
  }

  Future<Map<String, dynamic>> getVideoDetail(int id) async {
    final res = await _get(_uri('/api/videos/$id'));
    if (res.statusCode != 200) throw Exception('Video detail error');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> scanVideos() async {
    await _post(_uri('/api/videos/scan'));
  }

  Future<void> addExistingVideo(String drive, String path) async {
    final res = await _post(
      _uri('/api/videos/add-existing'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'drive': drive, 'path': path}),
    );
    if (res.statusCode >= 300) {
      var message = 'Could not add video (${res.statusCode})';
      try {
        message =
            (jsonDecode(res.body) as Map<String, dynamic>)['detail']
                ?.toString() ??
            message;
      } catch (_) {}
      throw Exception(message);
    }
  }

  Future<void> saveVideoProgress(
    int id,
    double positionSeconds, {
    double? durationSeconds,
    bool completed = false,
  }) async {
    try {
      await _post(
        _uri('/api/videos/$id/progress'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'position_seconds': positionSeconds,
          if (durationSeconds != null && durationSeconds > 0)
            'duration_seconds': durationSeconds,
          'completed': completed,
        }),
      );
    } catch (_) {}
  }

  // ============================================================================
  // YOUTUBE / YOUTUBE MUSIC DOWNLOADER ENDPOINTS
  // ============================================================================
  Future<Map<String, dynamic>> getDownloaderStatus() async {
    final res = await _get(_uri('/api/downloader/status'));
    if (res.statusCode != 200) throw Exception('Downloader status error');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<String> startDownload({
    required String url,
    required String drive,
    required String mode,
    required bool downloadSubs,
    String subfolder = '',
    bool ignoreArchive = false,
  }) async {
    final res = await _post(
      _uri('/api/downloader/start'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'url': url,
        'drive': drive,
        'mode': mode,
        'download_subs': downloadSubs,
        'subfolder': subfolder,
        'ignore_archive': ignoreArchive,
      }),
    );
    if (res.statusCode == 507) {
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      throw InsufficientStorageException(
        drive: (body['drive'] as String?) ?? drive,
        requiredBytes: (body['required_bytes'] as num?)?.toInt() ?? 0,
        availableBytes: (body['available_bytes'] as num?)?.toInt() ?? 0,
        message:
            'Insufficient storage on ${(body['drive'] as String?) ?? drive}',
      );
    }
    if (res.statusCode >= 300) {
      throw Exception(jsonDecode(res.body)['detail'] ?? 'Start failed');
    }
    return jsonDecode(res.body)['job_id'] as String;
  }

  Future<List<dynamic>> getDownloadJobs() async {
    final res = await _get(_uri('/api/downloader/jobs'));
    if (res.statusCode != 200) return [];
    return (jsonDecode(res.body)['jobs'] as List<dynamic>?) ?? [];
  }

  Future<List<dynamic>> getDownloadJobsStrict() async {
    final res = await _get(_uri('/api/downloader/jobs'));
    if (res.statusCode != 200) {
      throw HttpStatusException(
        res.statusCode,
        'Failed to load jobs (${res.statusCode})',
      );
    }
    return (jsonDecode(res.body)['jobs'] as List<dynamic>?) ?? [];
  }

  Future<Map<String, dynamic>> cleanupDownloads({bool dryRun = true}) async {
    final res = await _post(
      _uri('/api/downloader/cleanup', {'dry_run': dryRun ? 'true' : 'false'}),
    );
    if (res.statusCode >= 300) {
      throw HttpStatusException(
        res.statusCode,
        'Cleanup failed (${res.statusCode})',
      );
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> cancelDownloadJob(String jobId) async {
    await _post(_uri('/api/downloader/cancel/$jobId'));
  }

  Future<String> retryDownloadJob(String jobId) async {
    final res = await _post(_uri('/api/downloader/retry/$jobId'));
    if (res.statusCode == 507) {
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      throw InsufficientStorageException(
        drive: (body['drive'] as String?) ?? '',
        requiredBytes: (body['required_bytes'] as num?)?.toInt() ?? 0,
        availableBytes: (body['available_bytes'] as num?)?.toInt() ?? 0,
        message: 'Insufficient storage on ${(body['drive'] as String?) ?? ''}',
      );
    }
    if (res.statusCode >= 300) {
      throw Exception(_parseDetail(res.body, 'Retry failed'));
    }
    return jsonDecode(res.body)['job_id'] as String;
  }

  Future<List<dynamic>> getRecent({int days = 30}) async {
    final res = await _get(_uri('/api/recent', {'days': '$days'}));
    if (res.statusCode != 200) return [];
    return (jsonDecode(res.body)['items'] as List<dynamic>?) ?? [];
  }

  // ============================================================================
  // BOOKS & READING ENDPOINTS
  // ============================================================================
  String bookCoverUrl(int id) => _mediaUrl('/api/books/$id/cover');
  String bookPdfPageUrl(int id, int page, {double scale = 1.6}) =>
      _mediaUrl('/api/books/$id/page', {'page': '$page', 'scale': '$scale'});
  String bookPageUrl(int id, int pageNum, {double scale = 1.6}) =>
      _mediaUrl('/api/books/$id/page/$pageNum', {'scale': '$scale'});
  String bookPageThumbUrl(int id, int pageNum) =>
      _mediaUrl('/api/books/$id/page/$pageNum/thumb');
  String bookRawUrl(int id) => _mediaUrl('/api/books/$id/raw');

  Future<Map<String, dynamic>> getBooksStatus() async {
    final res = await _get(_uri('/api/books/status'));
    if (res.statusCode != 200) throw Exception('Books status error');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getBooks({
    String q = '',
    String? drive,
    bool includeOffline = false,
    int limit = 60,
    int offset = 0,
  }) async {
    final params = <String, String>{'limit': '$limit', 'offset': '$offset'};
    if (q.isNotEmpty) params['q'] = q;
    if (drive != null && drive.isNotEmpty) params['drive'] = drive;
    if (includeOffline) params['include_offline'] = 'true';
    final res = await _get(_uri('/api/books', params));
    if (res.statusCode != 200) throw Exception('Books error');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getBooksAnalytics() async {
    final res = await _get(_uri('/api/books/analytics'));
    if (res.statusCode != 200) {
      throw Exception('Books analytics error ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> uploadBookPaths(
    String drive,
    List<String> paths, {
    void Function(int sent, int total)? onProgress,
  }) async {
    final uploadUri = _uri('/api/books/upload');
    final streamed = await _sendWithProgress(uploadUri, (target) async {
      final req = http.MultipartRequest('POST', target)
        ..fields['drive'] = drive;
      for (final p in paths) {
        req.files.add(await http.MultipartFile.fromPath('files', p));
      }
      return req;
    }, onProgress);
    final body = await streamed.stream.bytesToString();
    if (streamed.statusCode >= 300) {
      throw Exception('Book upload failed: ${streamed.statusCode}');
    }
    return jsonDecode(body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> uploadBookFiles(
    String drive,
    List<PlatformFile> files, {
    void Function(int sent, int total)? onProgress,
  }) async {
    final uploadUri = _uri('/api/books/upload');
    final streamed = await _sendWithProgress(uploadUri, (target) async {
      final req = http.MultipartRequest('POST', target)
        ..fields['drive'] = drive;
      for (final f in files) {
        if (f.path != null && f.path!.isNotEmpty) {
          req.files.add(await http.MultipartFile.fromPath('files', f.path!));
        } else {
          final bytes = await f.readAsBytes();
          req.files.add(
            http.MultipartFile.fromBytes('files', bytes, filename: f.name),
          );
        }
      }
      return req;
    }, onProgress);
    final body = await streamed.stream.bytesToString();
    if (streamed.statusCode >= 300) {
      throw Exception('Book upload failed: ${streamed.statusCode}');
    }
    return jsonDecode(body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> importBookFromHdd(
    String drive,
    String path,
  ) async {
    final res = await _post(
      _uri('/api/books/import'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'drive': drive, 'path': path}),
    );
    if (res.statusCode >= 300) {
      throw Exception('Book import failed: ${res.statusCode} ${res.body}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> scanBooks() async {
    await _post(_uri('/api/books/scan'));
  }

  Future<Map<String, dynamic>> getBookDetail(int id) async {
    final res = await _get(_uri('/api/books/$id'));
    if (res.statusCode != 200) throw Exception('Book detail error');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getBookContent(int id, {int? chapter}) async {
    final params = chapter != null ? {'chapter': '$chapter'} : null;
    final res = await _get(_uri('/api/books/$id/content', params));
    if (res.statusCode != 200) {
      throw Exception('Book content error ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getBookChapters(int id) async {
    final res = await _get(_uri('/api/books/$id/chapters'));
    if (res.statusCode != 200) {
      throw Exception('Book chapters error ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getBookChapter(int id, int chapterIndex) async {
    final res = await _get(_uri('/api/books/$id/chapters/$chapterIndex'));
    if (res.statusCode != 200) {
      throw Exception('Book chapter error ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getBookToc(int id) async {
    final res = await _get(_uri('/api/books/$id/toc'));
    if (res.statusCode != 200) {
      throw Exception('Book TOC error ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getBookRelinkCandidates(int id) async {
    final res = await _get(_uri('/api/books/$id/relink-candidates'));
    if (res.statusCode != 200) {
      throw Exception('Relink candidates error ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> relinkBook(
    int id,
    String drive,
    String relPath,
  ) async {
    final res = await _post(
      _uri('/api/books/$id/relink'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'drive': drive, 'rel_path': relPath}),
    );
    if (res.statusCode >= 300) {
      throw Exception('Relink failed: ${res.statusCode} ${res.body}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> saveBookProgress(
    int id,
    int pageIndex, {
    int? currentPage,
    int? currentChapter,
    double? scrollRatio,
    double? progressPct,
    bool? completed,
  }) async {
    try {
      final payload = <String, dynamic>{
        'resume_position_seconds': 0.0,
        'resume_chapter_index': pageIndex,
        'current_page': currentPage ?? (pageIndex + 1),
        'current_chapter': currentChapter ?? pageIndex,
      };
      if (scrollRatio != null) payload['scroll_ratio'] = scrollRatio;
      if (progressPct != null) payload['progress_pct'] = progressPct;
      if (completed != null) payload['completed'] = completed;
      await _post(
        _uri('/api/books/$id/progress'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode(payload),
      );
    } catch (_) {}
  }

  Future<Map<String, dynamic>> getBookState(int id) async {
    final res = await _get(_uri('/api/books/$id/state'));
    if (res.statusCode != 200) {
      throw Exception('Book state error ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getBookBookmarks(int id) async {
    final res = await _get(_uri('/api/books/$id/bookmarks'));
    if (res.statusCode != 200) {
      throw Exception('Bookmarks error ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> createBookBookmark(
    int id, {
    required int pageNumber,
    int chapterIndex = 0,
    double scrollRatio = 0.0,
    String label = '',
  }) async {
    final res = await _post(
      _uri('/api/books/$id/bookmarks'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'page_number': pageNumber,
        'chapter_index': chapterIndex,
        'scroll_ratio': scrollRatio,
        'label': label,
      }),
    );
    if (res.statusCode >= 300) {
      throw Exception('Create bookmark failed: ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> deleteBookBookmark(int id, int bookmarkId) async {
    final res = await _delete(_uri('/api/books/$id/bookmarks/$bookmarkId'));
    if (res.statusCode >= 300) {
      throw Exception('Delete bookmark failed: ${res.statusCode}');
    }
  }

  Future<Map<String, dynamic>> getBookAnnotations(int id) async {
    final res = await _get(_uri('/api/books/$id/annotations'));
    if (res.statusCode != 200) {
      throw Exception('Annotations error ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> createBookAnnotation(
    int id, {
    int pageNumber = 0,
    int chapterIndex = 0,
    String selectedText = '',
    String note = '',
    String color = 'amber',
  }) async {
    final res = await _post(
      _uri('/api/books/$id/annotations'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'page_number': pageNumber,
        'chapter_index': chapterIndex,
        'selected_text': selectedText,
        'note': note,
        'color': color,
      }),
    );
    if (res.statusCode >= 300) {
      throw Exception('Create annotation failed: ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> updateBookAnnotation(
    int id,
    int annId, {
    String? note,
    String? color,
  }) async {
    final payload = <String, dynamic>{};
    if (note != null) payload['note'] = note;
    if (color != null) payload['color'] = color;
    final res = await _patch(
      _uri('/api/books/$id/annotations/$annId'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode(payload),
    );
    if (res.statusCode >= 300) {
      throw Exception('Update annotation failed: ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> deleteBookAnnotation(int id, int annId) async {
    final res = await _delete(_uri('/api/books/$id/annotations/$annId'));
    if (res.statusCode >= 300) {
      throw Exception('Delete annotation failed: ${res.statusCode}');
    }
  }

  Future<Map<String, dynamic>> recordBookReadingSession(
    int id, {
    required int durationSec,
    int pagesDelta = 0,
    String? startedAt,
  }) async {
    final res = await _post(
      _uri('/api/books/$id/reading-session'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'duration_sec': durationSec,
        'pages_delta': pagesDelta,
        'started_at': ?startedAt,
      }),
    );
    if (res.statusCode >= 300) {
      throw Exception('Reading session failed: ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<int?> deleteBook(int id) async {
    final res = await _delete(_uri('/api/books/$id'));
    if (res.statusCode >= 300) throw Exception('Delete book failed');
    try {
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      return body['trash_id'] as int?;
    } catch (_) {
      return null;
    }
  }

  // ==================== DASHBOARD, SEARCH, TRASH, DUPLICATES ====================
  Future<Map<String, dynamic>> getDashboard() async {
    final res = await _get(
      _uri('/api/dashboard'),
      timeout: const Duration(seconds: 8),
    );
    if (res.statusCode != 200) {
      throw Exception('Dashboard error ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<List<dynamic>> getDashboardRecent({int limit = 60}) async {
    final res = await _get(
      _uri('/api/dashboard/recent', {'limit': '$limit'}),
      timeout: const Duration(seconds: 8),
    );
    if (res.statusCode != 200) {
      throw Exception('Recent error ${res.statusCode}');
    }
    return (jsonDecode(res.body)['items'] as List<dynamic>?) ?? [];
  }

  Future<Map<String, dynamic>> getVolumeBreakdown(String drive) async {
    final res = await _get(
      _uri('/api/storage/volume-breakdown', {'drive': drive}),
      timeout: const Duration(seconds: 15),
    );
    if (res.statusCode != 200) throw Exception('Volume breakdown error');
    return (jsonDecode(res.body)['breakdown'] as Map<String, dynamic>?) ?? {};
  }

  Future<Map<String, dynamic>> getStorageHistory({String range = '7d'}) async {
    final res = await _get(
      _uri('/api/storage/history', {'range': range}),
      timeout: const Duration(seconds: 8),
    );
    if (res.statusCode != 200) {
      throw Exception('Storage history error ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> globalSearch(
    String q, {
    String category = 'all',
    int page = 1,
    int limit = 20,
    String? drive,
    String? type,
    String? dateFrom,
    String? dateTo,
    int? minSize,
    int? maxSize,
    bool fuzzy = true,
  }) async {
    final params = <String, String>{
      'q': q,
      'category': category,
      'page': '$page',
      'limit': '$limit',
      'fuzzy': fuzzy ? 'true' : 'false',
    };
    if (drive != null && drive.isNotEmpty) params['drive'] = drive;
    if (type != null && type.isNotEmpty) params['type'] = type;
    if (dateFrom != null && dateFrom.isNotEmpty) params['date_from'] = dateFrom;
    if (dateTo != null && dateTo.isNotEmpty) params['date_to'] = dateTo;
    if (minSize != null) params['min_size'] = '$minSize';
    if (maxSize != null) params['max_size'] = '$maxSize';

    final res = await _get(_uri('/api/search', params));
    if (res.statusCode != 200) {
      throw Exception('Search error ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getSearchStatus() async {
    final res = await _get(_uri('/api/search/status'));
    if (res.statusCode != 200) {
      throw Exception('Search status error ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  // ============================================================================
  // DOCUMENTS & NOTES ENDPOINTS
  // ============================================================================
  String _parseDetail(String body, String fallback) {
    try {
      final dec = jsonDecode(body);
      if (dec is Map && dec['detail'] != null) return '${dec['detail']}';
    } catch (_) {}
    return fallback;
  }

  Future<Map<String, dynamic>> getDocsTree(String drive) async {
    final res = await _get(_uri('/api/docs/tree', {'drive': drive}));
    if (res.statusCode != 200) {
      throw HttpStatusException(
        res.statusCode,
        'Docs tree error (${res.statusCode})',
      );
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> readDoc(String drive, String path) async {
    final res = await _get(
      _uri('/api/docs/read', {'drive': drive, 'path': path}),
    );
    if (res.statusCode != 200) {
      throw HttpStatusException(
        res.statusCode,
        'Read doc error (${res.statusCode})',
      );
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> docsMkdir(String drive, String path, String name) async {
    final res = await _post(
      _uri('/api/docs/mkdir'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'drive': drive, 'path': path, 'name': name}),
    );
    if (res.statusCode >= 300) {
      throw HttpStatusException(
        res.statusCode,
        _parseDetail(res.body, 'Create folder failed'),
      );
    }
  }

  Future<Map<String, dynamic>> createDoc(
    String drive,
    String folderPath,
    String filename, {
    String content = '',
  }) async {
    final res = await _post(
      _uri('/api/docs/create'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'drive': drive,
        'path': folderPath,
        'filename': filename,
        'content': content,
      }),
    );
    if (res.statusCode >= 300) {
      throw HttpStatusException(
        res.statusCode,
        _parseDetail(res.body, 'Create doc failed'),
      );
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> saveDoc(
    String drive,
    String path,
    String content, {
    String? expectedRevision,
    bool force = false,
  }) async {
    final res = await _post(
      _uri('/api/docs/save'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'drive': drive,
        'path': path,
        'content': content,
        'expected_revision': ?expectedRevision,
        'force': force,
      }),
    );
    if (res.statusCode == 409) {
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      throw DocRevisionConflictException(
        currentRevision: (body['current_revision'] as String?) ?? '',
        currentContent: (body['current_content'] as String?) ?? '',
      );
    }
    if (res.statusCode >= 300) {
      throw HttpStatusException(
        res.statusCode,
        _parseDetail(res.body, 'Save failed'),
      );
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<List<Map<String, dynamic>>> getDocHistory(
    String drive,
    String path,
  ) async {
    final res = await _get(
      _uri('/api/docs/history', {'drive': drive, 'path': path}),
    );
    if (res.statusCode != 200) {
      throw HttpStatusException(
        res.statusCode,
        'History error (${res.statusCode})',
      );
    }
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    return (body['revisions'] as List<dynamic>? ?? [])
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();
  }

  Future<Map<String, dynamic>> restoreDocRevision(
    String drive,
    String path,
    String revisionId,
  ) async {
    final res = await _post(
      _uri('/api/docs/restore-revision'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'drive': drive,
        'path': path,
        'revision_id': revisionId,
      }),
    );
    if (res.statusCode >= 300) {
      throw HttpStatusException(
        res.statusCode,
        _parseDetail(res.body, 'Restore revision failed'),
      );
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> docsRename(String drive, String path, String newName) async {
    final res = await _post(
      _uri('/api/docs/rename'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'drive': drive, 'path': path, 'new_name': newName}),
    );
    if (res.statusCode >= 300) {
      throw HttpStatusException(
        res.statusCode,
        _parseDetail(res.body, 'Rename failed'),
      );
    }
  }

  Future<int?> docsDelete(String drive, String path) async {
    final res = await _delete(
      _uri('/api/docs/item', {'drive': drive, 'path': path}),
    );
    if (res.statusCode >= 300) {
      throw HttpStatusException(
        res.statusCode,
        _parseDetail(res.body, 'Delete failed'),
      );
    }
    try {
      final dec = jsonDecode(res.body);
      if (dec is Map && dec['trash_id'] != null) {
        return (dec['trash_id'] as num).toInt();
      }
    } catch (_) {}
    return null;
  }

  Future<List<dynamic>> getTrash() async {
    final res = await _get(_uri('/api/trash'));
    if (res.statusCode != 200) throw Exception('Trash error ${res.statusCode}');
    return (jsonDecode(res.body)['items'] as List<dynamic>?) ?? [];
  }

  Future<Map<String, dynamic>> restoreTrash(int id) async {
    final res = await _post(_uri('/api/trash/$id/restore'));
    if (res.statusCode >= 300) {
      throw Exception(jsonDecode(res.body)['detail'] ?? 'Restore failed');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> deleteTrashPermanent(int id) async {
    final res = await _delete(_uri('/api/trash/$id'));
    if (res.statusCode >= 300) throw Exception('Permanent delete failed');
  }

  Future<Map<String, dynamic>> emptyTrash() async {
    final res = await _post(_uri('/api/trash/empty'));
    if (res.statusCode >= 300) throw Exception('Empty trash failed');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getDuplicates({String? drive}) async {
    final res = await _get(
      _uri('/api/duplicates', drive != null ? {'drive': drive} : null),
      timeout: const Duration(seconds: 60),
    );
    if (res.statusCode != 200) {
      throw Exception('Duplicate scan error ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<int> resolveDuplicates(List<Map<String, String>> files) async {
    final res = await _post(
      _uri('/api/duplicates/resolve'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'files': files}),
    );
    if (res.statusCode >= 300) throw Exception('Resolve duplicates failed');
    return (jsonDecode(res.body)['trashed_count'] as int?) ?? 0;
  }

  Future<Map<String, dynamic>> getSimilarMusicDuplicates({
    String? drive,
  }) async {
    final res = await _get(
      _uri(
        '/api/duplicates/music-similar',
        drive != null ? {'drive': drive} : null,
      ),
      timeout: const Duration(seconds: 60),
    );
    if (res.statusCode != 200) {
      throw Exception('Same-song scan error ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<int> resolveSimilarMusicDuplicates({
    required int keepTrackId,
    required List<int> trashTrackIds,
  }) async {
    final res = await _post(
      _uri('/api/duplicates/music-similar/resolve'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'keep_track_id': keepTrackId,
        'trash_track_ids': trashTrackIds,
      }),
    );
    if (res.statusCode >= 300) {
      throw HttpStatusException(
        res.statusCode,
        _parseDetail(res.body, 'Resolve similar music failed'),
      );
    }
    return (jsonDecode(res.body)['trashed_count'] as int?) ?? 0;
  }

  // ==================== RESUMABLE UPLOADS & STORAGE HEALTH ====================
  BandwidthLimiter? bandwidthLimiter;

  Future<Map<String, dynamic>> initResumableUpload({
    required String drive,
    required String relDir,
    required String filename,
    required int totalBytes,
    String sha256Expected = '',
    String conflictMode = 'fail',
    int? sourceMtimeMs,
  }) async {
    final res = await _post(
      _uri('/api/uploads/init'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'drive': drive,
        'rel_dir': relDir,
        'filename': filename,
        'total_bytes': totalBytes,
        'sha256_expected': sha256Expected,
        'conflict_mode': conflictMode,
        'source_mtime_ms': ?sourceMtimeMs,
      }),
    );
    if (res.statusCode == 507) {
      final err = jsonDecode(res.body) as Map<String, dynamic>;
      throw InsufficientStorageException(
        drive: (err['drive'] as String?) ?? drive,
        requiredBytes: (err['required_bytes'] as int?) ?? totalBytes,
        availableBytes: (err['available_bytes'] as int?) ?? 0,
        message: (err['detail'] as String?) ?? 'Insufficient storage on server',
      );
    }
    if (res.statusCode == 409) {
      final err = jsonDecode(res.body) as Map<String, dynamic>;
      throw FileConflictException(
        path: (err['path'] as String?) ?? filename,
        existingSize: (err['existing_size'] as int?) ?? 0,
        reason:
            (err['reason'] as String?) ??
            (err['error'] as String?) ??
            'file_exists',
        message: (err['detail'] as String?) ?? 'File already exists',
      );
    }
    if (res.statusCode >= 500) {
      throw HttpStatusException(
        res.statusCode,
        'Server error (${res.statusCode})',
      );
    }
    if (res.statusCode >= 300) {
      throw Exception('Init upload failed: ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getResumableUploadStatus(String uploadId) async {
    final res = await _get(_uri('/api/uploads/$uploadId'));
    if (res.statusCode != 200) {
      throw HttpStatusException(
        res.statusCode,
        'Upload status error ${res.statusCode}',
      );
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> sendResumableChunk(
    String uploadId,
    int offset,
    List<int> bytes,
  ) async {
    final res = await _patch(
      _uri('/api/uploads/$uploadId'),
      headers: {
        'X-Chunk-Offset': '$offset',
        'Content-Type': 'application/octet-stream',
      },
      body: bytes,
    ).timeout(const Duration(seconds: 60));
    if (res.statusCode >= 500) {
      throw HttpStatusException(
        res.statusCode,
        'Chunk upload failed (${res.statusCode})',
      );
    }
    if (res.statusCode >= 300) {
      throw Exception('Chunk upload failed (${res.statusCode}): ${res.body}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> completeResumableUpload(
    String uploadId, {
    String sha256Expected = '',
  }) async {
    final res = await _post(
      _uri('/api/uploads/$uploadId/complete'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'sha256_expected': sha256Expected}),
    );
    if (res.statusCode == 422) {
      final err = jsonDecode(res.body) as Map<String, dynamic>;
      throw HashMismatchException(
        expected: (err['expected'] as String?) ?? sha256Expected,
        actual: (err['actual'] as String?) ?? '',
        message: (err['detail'] as String?) ?? 'Checksum mismatch',
      );
    }
    if (res.statusCode == 409) {
      final err = jsonDecode(res.body) as Map<String, dynamic>;
      throw FileConflictException(
        path: (err['path'] as String?) ?? uploadId,
        existingSize: (err['existing_size'] as int?) ?? 0,
        reason:
            (err['reason'] as String?) ??
            (err['error'] as String?) ??
            'file_exists',
        message: (err['detail'] as String?) ?? 'File already exists',
      );
    }
    if (res.statusCode >= 500) {
      throw HttpStatusException(
        res.statusCode,
        'Complete upload failed (${res.statusCode})',
      );
    }
    if (res.statusCode >= 300) {
      throw Exception('Complete upload failed: ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> cancelResumableUpload(String uploadId) async {
    try {
      await _delete(_uri('/api/uploads/$uploadId'));
    } catch (_) {}
  }

  Future<Map<String, dynamic>> getStorageHealth({bool refresh = false}) async {
    final res = await _get(
      _uri('/api/storage/health', refresh ? {'refresh': 'true'} : null),
      timeout: const Duration(seconds: 12),
    );
    if (res.statusCode != 200) {
      throw Exception('Storage health error ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> recordBackupSyncRun({
    required String startedAt,
    required String completedAt,
    required int filesScanned,
    required int filesUploaded,
    required int filesSkipped,
    required int filesFailed,
    required int verifiedBytes,
    required String status,
    String? errorMessage,
  }) async {
    try {
      await _post(
        _uri('/api/backups/sync-runs'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'started_at': startedAt,
          'completed_at': completedAt,
          'files_scanned': filesScanned,
          'files_uploaded': filesUploaded,
          'files_skipped': filesSkipped,
          'files_failed': filesFailed,
          'verified_bytes': verifiedBytes,
          'status': status,
          'error_message': ?errorMessage,
        }),
      );
    } catch (_) {}
  }

  Future<List<dynamic>> getBackupHistory({int limit = 25}) async {
    final res = await _get(_uri('/api/backups/history', {'limit': '$limit'}));
    if (res.statusCode != 200) {
      throw Exception('Backup history error ${res.statusCode}');
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    return (data['items'] as List<dynamic>?) ?? [];
  }

  Future<Map<String, dynamic>> fetchAuthMe() async {
    final res = await _get(
      _uri('/api/auth/me'),
      timeout: const Duration(seconds: 8),
    );
    if (res.statusCode != 200) {
      throw Exception('Auth info error ${res.statusCode}');
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    final role = (data['role'] as String? ?? 'admin').trim();
    deviceName = (data['device_name'] as String? ?? '').trim();
    tokenExpiresAt = data['expires_at'] as String?;
    await saveDeviceRole(role);
    final pid = (data['profile_id'] as num?)?.toInt() ?? 1;
    await _saveProfileMeta(
      id: pid,
      name: (data['profile_name'] as String? ?? 'Owner'),
      color: (data['avatar_color'] as String? ?? '#4F46E5'),
      owner: data['is_owner'] != false && pid == 1 || data['is_owner'] == true,
    );
    final sid = (data['server_id'] as String? ?? '').trim();
    if (sid.isNotEmpty && savedServerId.isEmpty) {
      await saveServerId(sid);
    }
    final activeRemoteUrl = (data['active_remote_url'] as String? ?? '').trim();
    final ptrUrl = (data['sync_pointer_url'] as String? ?? '').trim();
    final sKey = (data['sync_key'] as String? ?? '').trim();
    await endpointManager.updateRemoteFromLanSync(
      activeRemoteUrl,
      pointerUrl: ptrUrl.isNotEmpty ? ptrUrl : null,
      syncKeyValue: sKey.isNotEmpty ? sKey : null,
    );
    final devId = (data['device_id'] as num?)?.toInt();
    if (devId != null && devId > 0) {
      deviceId = devId;
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setInt(_deviceIdPrefKey, devId);
        hardwareKeyRegistered =
            prefs.getBool(_hwKeyPrefKey(savedServerId, devId)) ?? false;
      } catch (_) {}
      unawaited(ensureAndRegisterHardwareKey());
    }
    return data;
  }

  Future<bool> toggleTrackFavorite(int trackId, {bool? favorite}) async {
    final res = await _post(
      _uri('/api/music/tracks/$trackId/favorite'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode(favorite == null ? {} : {'favorite': favorite}),
    );
    if (res.statusCode >= 300) {
      throw Exception('Favorite toggle failed: ${res.statusCode}');
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    return data['is_favorite'] == true;
  }

  Future<List<dynamic>> getFavoriteTracks() async {
    final res = await _get(_uri('/api/music/favorites'));
    if (res.statusCode != 200) {
      throw Exception('Favorites error: ${res.statusCode}');
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    return (data['tracks'] as List<dynamic>?) ?? [];
  }

  Future<List<Map<String, dynamic>>> getDevices() async {
    final res = await _get(
      _uri('/api/devices'),
      timeout: const Duration(seconds: 8),
    );
    if (res.statusCode != 200) {
      throw Exception('Devices error ${res.statusCode}');
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    return (data['devices'] as List? ?? []).cast<Map<String, dynamic>>();
  }

  Future<void> revokeDevice(String deviceId) async {
    final res = await _post(_uri('/api/devices/$deviceId/revoke'));
    if (res.statusCode >= 300) {
      throw Exception('Revoke failed (${res.statusCode})');
    }
  }

  Future<List<Map<String, dynamic>>> getAuditLogs({
    int limit = 100,
    String action = '',
  }) async {
    final params = <String, String>{'limit': '$limit'};
    if (action.isNotEmpty) params['action'] = action;
    final res = await _get(
      _uri('/api/audit', params),
      timeout: const Duration(seconds: 8),
    );
    if (res.statusCode != 200) {
      throw Exception('Audit log error ${res.statusCode}');
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    return ((data['items'] ?? data['logs']) as List? ?? [])
        .cast<Map<String, dynamic>>();
  }

  Future<void> enforceThumbnailCacheLimit() async {
    if (kIsWeb) return;
    const limitBytes = _defaultThumbCacheLimitBytes;
    try {
      final tmp = await getTemporaryDirectory();
      final cacheDir = Directory('${tmp.path}/nodecloud_pinned_media_cache');
      if (!await cacheDir.exists()) return;
      final entries = <(File, int, DateTime)>[];
      int total = 0;
      await for (final ent in cacheDir.list(
        recursive: true,
        followLinks: false,
      )) {
        if (ent is File) {
          try {
            final st = await ent.stat();
            total += st.size;
            entries.add((ent, st.size, st.modified));
          } catch (_) {}
        }
      }
      if (total <= limitBytes) return;
      entries.sort((a, b) => a.$3.compareTo(b.$3));
      for (final item in entries) {
        if (total <= limitBytes) break;
        try {
          await item.$1.delete();
          total -= item.$2;
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<void> clearLocalMediaCache() async {
    try {
      await DefaultCacheManager().emptyCache();
    } catch (_) {}
    try {
      await pinnedCacheManager.emptyCache();
    } catch (_) {}
    try {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
    } catch (_) {}
    clearMemoryImageCache();
    failedThumbUrls.clear();
    if (!kIsWeb) {
      try {
        await for (final entity in Directory.systemTemp.list()) {
          if (entity is File &&
              entity.uri.pathSegments.last.startsWith('nodecloud_cover_')) {
            try {
              await entity.delete();
            } catch (_) {}
          }
        }
      } catch (_) {}
    }
  }

  Future<void> clearLocalProfileCaches() async {
    failedThumbUrls.clear();
    await clearLocalMediaCache();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('nodecloud_search_history_v1');
      await prefs.remove('nodecloud_music_state_v1');
      await prefs.remove('cam_backup_last_at');
    } catch (_) {}
    clearMemoryImageCache();
    failedThumbUrls.clear();
    if (!kIsWeb) {
      try {
        final docs = await getApplicationDocumentsDirectory();
        final ledger = File('${docs.path}/nodecloud_camera_ledger.json');
        if (await ledger.exists()) {
          await ledger.delete();
        }
      } catch (_) {}
    }
  }

  Future<void> unpairAndClearCache() async {
    await endpointManager.tailcatForwarder.stop();
    if (!kIsWeb && Platform.isAndroid && deviceId != null) {
      try {
        await _keystoreChannel.invokeMethod('deleteDeviceKeypair', {
          'alias': _keystoreAlias(savedServerId, deviceId!),
        });
      } catch (_) {}
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove(_hwKeyPrefKey(savedServerId, deviceId!));
        await prefs.remove(_deviceIdPrefKey);
      } catch (_) {}
    }
    deviceId = null;
    hardwareKeyRegistered = false;
    await saveToken('');
    await saveServerId('');
    await saveCertSha256('');
    await endpointManager.saveConfig(
      remoteUrl: '',
      pointerUrl: '',
      syncKeyValue: '',
      tailcatAddressValue: '',
    );
    await saveDeviceRole('admin');
    await _saveProfileMeta(id: 1, name: 'Owner', color: '#4F46E5', owner: true);
    deviceName = '';
    tokenExpiresAt = null;
    _identityVerifiedForSession = false;
    await clearLocalProfileCaches();
  }
}

class SignedHttpFileService extends FileService {
  final CloudApiClient _api;
  final int maxConcurrent;
  int _inFlight = 0;
  final Queue<Completer<void>> _waiters = Queue();

  SignedHttpFileService(this._api, {this.maxConcurrent = 3}) {
    concurrentFetches = maxConcurrent;
  }

  int get _effectiveConcurrency =>
      _api.endpointManager.routeMode == RouteMode.online
      ? (maxConcurrent < 2 ? maxConcurrent : 2)
      : maxConcurrent;

  Future<void> _acquire() async {
    if (_inFlight < _effectiveConcurrency) {
      _inFlight++;
      return;
    }
    final c = Completer<void>();
    _waiters.addLast(c);
    await c.future;
  }

  void _release() {
    if (_waiters.isNotEmpty) {
      final next = _waiters.removeFirst();
      if (!next.isCompleted) next.complete();
    } else if (_inFlight > 0) {
      _inFlight--;
    }
  }

  Uri _resolveLiveUri(String rawUrl) {
    final parsed = Uri.parse(rawUrl);
    final active = _api.endpointManager.activeBaseUrl.trim();
    if (active.isEmpty) return parsed;
    final base = Uri.parse(active);
    if (!parsed.hasScheme || parsed.path.startsWith('/api/')) {
      final rel = parsed.hasQuery
          ? '${parsed.path}?${parsed.query}'
          : parsed.path;
      return base.resolve(rel.startsWith('/') ? rel : '/$rel');
    }
    return parsed;
  }

  Future<http.StreamedResponse> _sendSignedOnce(
    Uri targetUri,
    Map<String, String>? extraHeaders,
  ) async {
    final sigHdrs = await _api._buildSignedHeaders('GET', targetUri);
    final req = http.Request('GET', targetUri);
    req.headers.addAll(_api._headers({...sigHdrs, ...?extraHeaders}));
    return _api.mediaHttpClient.send(req).timeout(const Duration(seconds: 20));
  }

  @override
  Future<FileServiceResponse> get(
    String url, {
    Map<String, String>? headers,
  }) async {
    if (_api.isAuthSuspended) {
      throw UnauthorizedException(
        'Authentication suspended until re-paired',
        true,
      );
    }
    if (url.isEmpty || _api.failedThumbUrls.contains(url)) {
      throw HttpStatusException(404, 'Image unavailable');
    }

    await _acquire();
    try {
      var targetUri = _resolveLiveUri(url);
      if (_api.failedThumbUrls.contains(targetUri.toString())) {
        throw HttpStatusException(404, 'Image unavailable');
      }

      http.StreamedResponse streamed;
      try {
        streamed = await _sendSignedOnce(targetUri, headers);
      } on SocketException catch (e) {
        if (!_api.endpointManager.canFailover) rethrow;
        final prev = _api.endpointManager.activeBaseUrl;
        await _api.endpointManager.refreshRoute();
        final nextBase = _api.endpointManager.activeBaseUrl;
        if (nextBase.isEmpty || nextBase == prev) {
          Error.throwWithStackTrace(e, StackTrace.current);
        }
        targetUri = _resolveLiveUri(url);
        streamed = await _sendSignedOnce(targetUri, headers);
      } on TimeoutException catch (e) {
        if (!_api.endpointManager.canFailover) rethrow;
        final prev = _api.endpointManager.activeBaseUrl;
        await _api.endpointManager.refreshRoute();
        final nextBase = _api.endpointManager.activeBaseUrl;
        if (nextBase.isEmpty || nextBase == prev) {
          Error.throwWithStackTrace(e, StackTrace.current);
        }
        targetUri = _resolveLiveUri(url);
        streamed = await _sendSignedOnce(targetUri, headers);
      }

      if (streamed.statusCode == 404) {
        unawaited(streamed.stream.drain<void>().catchError((_) {}));
        _api.failedThumbUrls.add(url);
        _api.failedThumbUrls.add(targetUri.toString());
        throw HttpStatusException(404, 'Image not found');
      }
      if (streamed.statusCode == 401) {
        Future<void> checkUnauthorized(http.StreamedResponse response) async {
          final body = await response.stream.bytesToString();
          _api._checkAuth(401, body: body, headers: response.headers);
        }

        try {
          await checkUnauthorized(streamed);
        } on RequestTimestampExpiredException {
          streamed = await _sendSignedOnce(targetUri, headers);
          if (streamed.statusCode == 401) {
            await checkUnauthorized(streamed);
          }
        }
      }

      return HttpGetResponse(streamed, targetUri);
    } finally {
      _release();
    }
  }
}
