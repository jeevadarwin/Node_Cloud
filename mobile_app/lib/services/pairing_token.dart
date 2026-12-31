import 'dart:convert';

class PairingTokenException implements Exception {
  final String message;
  const PairingTokenException(this.message);

  @override
  String toString() => message;
}

class PairingPayload {
  final String serverId;
  final String token;
  final String localUrl;
  final String remoteUrl;
  final String syncPointerUrl;
  final String syncKey;
  final String tlsFingerprint;
  final String device;
  final String role;
  final String profileId;
  final String profileName;
  final String tailcatAddress;
  final int? deviceId;

  const PairingPayload({
    required this.serverId,
    required this.token,
    required this.localUrl,
    this.remoteUrl = '',
    this.syncPointerUrl = '',
    this.syncKey = '',
    this.tlsFingerprint = '',
    this.device = 'Device',
    this.role = 'admin',
    this.profileId = '',
    this.profileName = '',
    this.tailcatAddress = '',
    this.deviceId,
  });
}

class PairingTokenParser {
  static const String _invalidMsg =
      'Invalid pairing token — copy the full token from your PC admin panel.';

  static bool _isValidHttpUrl(String url) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return false;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasAuthority) return false;
    return uri.scheme == 'http' || uri.scheme == 'https';
  }

  static String _normalizeLocalUrlForFingerprint(
    String localUrl,
    String tlsFingerprint,
  ) {
    final cleanUrl = localUrl.trim();
    if (cleanUrl.isEmpty || tlsFingerprint.trim().isEmpty) return cleanUrl;
    final uri = Uri.tryParse(cleanUrl);
    if (uri == null || !uri.hasAuthority) return cleanUrl;
    if (uri.scheme.toLowerCase() == 'http') {
      return uri.replace(scheme: 'https').toString();
    }
    return cleanUrl;
  }

  static PairingPayload parse(String input) {
    final raw = input.trim();
    if (raw.isEmpty) {
      throw const PairingTokenException(_invalidMsg);
    }

    if (raw.startsWith('NC1.')) {
      final body = raw.substring(4).trim();
      if (body.isEmpty) {
        throw const PairingTokenException(_invalidMsg);
      }
      final remainder = body.length % 4;
      final padded = remainder == 0 ? body : body + ('=' * (4 - remainder));
      Map<String, dynamic> data;
      try {
        final decoded = utf8.decode(base64Url.decode(padded));
        final parsed = jsonDecode(decoded);
        if (parsed is! Map) {
          throw const PairingTokenException(_invalidMsg);
        }
        data = Map<String, dynamic>.from(parsed);
      } catch (_) {
        throw const PairingTokenException(_invalidMsg);
      }

      if (data['v'] != 1) {
        throw const PairingTokenException(_invalidMsg);
      }
      final token = (data['t'] ?? '').toString().trim();
      final tlsFingerprint = (data['f'] ?? '').toString().trim();
      final localUrl = _normalizeLocalUrlForFingerprint(
        (data['l'] ?? '').toString().trim(),
        tlsFingerprint,
      );
      final remoteUrl = (data['r'] ?? '').toString().trim();
      final tailcatAddress = (data['tc'] ?? '').toString().trim();
      if (token.isEmpty ||
          (!_isValidHttpUrl(localUrl) &&
              !_isValidHttpUrl(remoteUrl) &&
              !_isValidTailcatAddress(tailcatAddress))) {
        throw const PairingTokenException(_invalidMsg);
      }
      return PairingPayload(
        serverId: (data['s'] ?? '').toString().trim(),
        token: token,
        localUrl: localUrl,
        remoteUrl: remoteUrl,
        syncPointerUrl: (data['p'] ?? '').toString().trim(),
        syncKey: (data['k'] ?? '').toString().trim(),
        tlsFingerprint: tlsFingerprint,
        device: (data['d'] ?? 'Device').toString().trim(),
        role: (data['o'] ?? 'admin').toString().trim(),
        profileId: (data['i'] ?? '').toString().trim(),
        profileName: (data['n'] ?? '').toString().trim(),
        deviceId: int.tryParse((data['di'] ?? '').toString()),
        tailcatAddress: _isValidTailcatAddress(tailcatAddress)
            ? tailcatAddress
            : '',
      );
    }

    // Legacy JSON QR payload fallback
    if (raw.startsWith('{')) {
      Map<String, dynamic> data;
      try {
        final parsed = jsonDecode(raw);
        if (parsed is! Map) {
          throw const PairingTokenException(_invalidMsg);
        }
        data = Map<String, dynamic>.from(parsed);
      } catch (_) {
        throw const PairingTokenException(_invalidMsg);
      }

      final token = (data['token'] ?? '').toString().trim();
      final tlsFingerprint =
          (data['tls_fingerprint'] ?? data['cert_sha256'] ?? '')
              .toString()
              .trim();
      final localUrl = _normalizeLocalUrlForFingerprint(
        (data['local_url'] ?? data['url'] ?? '').toString().trim(),
        tlsFingerprint,
      );
      final remoteUrl = (data['remote_url'] ?? '').toString().trim();
      final tailcatAddress = (data['tc'] ?? data['tailcat_address'] ?? '')
          .toString()
          .trim();
      if (token.isEmpty ||
          (!_isValidHttpUrl(localUrl) &&
              !_isValidHttpUrl(remoteUrl) &&
              !_isValidTailcatAddress(tailcatAddress))) {
        throw const PairingTokenException(_invalidMsg);
      }
      return PairingPayload(
        serverId: (data['server_id'] ?? '').toString().trim(),
        token: token,
        localUrl: localUrl,
        remoteUrl: remoteUrl,
        syncPointerUrl: (data['sync_pointer_url'] ?? '').toString().trim(),
        syncKey: (data['sync_key'] ?? '').toString().trim(),
        tlsFingerprint: tlsFingerprint,
        device: (data['device'] ?? 'Device').toString().trim(),
        role: (data['role'] ?? 'admin').toString().trim(),
        profileId: (data['i'] ?? data['profile_id'] ?? '').toString().trim(),
        profileName: (data['n'] ?? data['profile_name'] ?? '')
            .toString()
            .trim(),
        deviceId: int.tryParse((data['device_id'] ?? '').toString()),
        tailcatAddress: _isValidTailcatAddress(tailcatAddress)
            ? tailcatAddress
            : '',
      );
    }

    throw const PairingTokenException(_invalidMsg);
  }

  static bool _isValidTailcatAddress(String address) =>
      address.length >= 24 &&
      address.length <= 8192 &&
      RegExp(r'^tc[A-Za-z0-9_-]+$').hasMatch(address);
}
