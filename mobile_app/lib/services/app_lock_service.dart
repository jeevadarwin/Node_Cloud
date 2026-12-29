import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:local_auth/local_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';

class AppLockService extends ChangeNotifier {
  static const _prefEnabled = 'app_lock_enabled';
  static const _prefBio = 'app_lock_biometrics';
  static const _prefDelay = 'app_lock_delay_sec';
  static const _prefFlagSecure = 'app_lock_flag_secure';
  static const _prefFallbackSalt = 'app_lock_pin_salt_fb';
  static const _prefFallbackHash = 'app_lock_pin_hash_fb';
  static const _securePinSalt = 'nodecloud_lock_pin_salt';
  static const _securePinHash = 'nodecloud_lock_pin_hash';

  static const _secureStorage = FlutterSecureStorage();
  static const _secChannel = MethodChannel('com.nodecloud/security');
  final LocalAuthentication _localAuth = LocalAuthentication();

  bool enabled = false;
  bool biometricsEnabled = false;
  int lockDelaySeconds = 0; // 0 = Immediately, 60 = 1m, 300 = 5m
  bool hideInRecents = false;
  bool loaded = false;

  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      enabled = prefs.getBool(_prefEnabled) ?? false;
      biometricsEnabled = prefs.getBool(_prefBio) ?? false;
      lockDelaySeconds = prefs.getInt(_prefDelay) ?? 0;
      hideInRecents = prefs.getBool(_prefFlagSecure) ?? false;

      if (enabled) {
        String? sHash;
        try {
          sHash = await _secureStorage.read(key: _securePinHash);
        } catch (_) {}
        final fbHash = prefs.getString(_prefFallbackHash);
        if ((sHash == null || sHash.isEmpty) && (fbHash == null || fbHash.isEmpty)) {
          enabled = false;
          biometricsEnabled = false;
          await prefs.setBool(_prefEnabled, false);
          await prefs.setBool(_prefBio, false);
        }
      }
    } catch (_) {}
    loaded = true;
    await applyFlagSecure();
    notifyListeners();
  }

  String _hashPin(String salt, String pin) {
    return sha256.convert(utf8.encode('$salt:$pin')).toString();
  }

  Future<void> enableWithPin(String pin) async {
    final cleanPin = pin.trim();
    final rng = Random.secure();
    final saltBytes = List<int>.generate(16, (_) => rng.nextInt(256));
    final salt = base64UrlEncode(saltBytes);
    final hash = _hashPin(salt, cleanPin);

    final prefs = await SharedPreferences.getInstance();
    // Always persist salted SHA-256 hash in SharedPreferences as fallback
    // in case OEM Android Keystore drops FlutterSecureStorage entries.
    await prefs.setString(_prefFallbackSalt, salt);
    await prefs.setString(_prefFallbackHash, hash);

    try {
      await _secureStorage.write(key: _securePinSalt, value: salt);
      await _secureStorage.write(key: _securePinHash, value: hash);
    } catch (_) {}

    await prefs.setBool(_prefEnabled, true);
    enabled = true;
    notifyListeners();
  }

  Future<void> disable() async {
    try {
      await _secureStorage.delete(key: _securePinSalt);
      await _secureStorage.delete(key: _securePinHash);
    } catch (_) {}
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_prefFallbackSalt);
    await prefs.remove(_prefFallbackHash);
    await prefs.setBool(_prefEnabled, false);
    await prefs.setBool(_prefBio, false);
    enabled = false;
    biometricsEnabled = false;
    notifyListeners();
  }

  Future<bool> verifyPin(String pin) async {
    final cleanPin = pin.trim();
    if (cleanPin.isEmpty) return false;
    String? salt;
    String? expected;
    try {
      salt = await _secureStorage.read(key: _securePinSalt);
      expected = await _secureStorage.read(key: _securePinHash);
    } catch (_) {}

    if (salt == null || expected == null || expected.isEmpty) {
      try {
        final prefs = await SharedPreferences.getInstance();
        salt = prefs.getString(_prefFallbackSalt);
        expected = prefs.getString(_prefFallbackHash);
      } catch (_) {}
    }

    if (salt == null || expected == null || expected.isEmpty) return false;
    final actual = _hashPin(salt, cleanPin);
    if (actual.length != expected.length) return false;
    int diff = 0;
    for (int i = 0; i < actual.length; i++) {
      diff |= actual.codeUnitAt(i) ^ expected.codeUnitAt(i);
    }
    return diff == 0;
  }

  Future<bool> canUseBiometrics() async {
    if (kIsWeb) return false;
    try {
      final canCheck = await _localAuth.canCheckBiometrics;
      final supported = await _localAuth.isDeviceSupported();
      return canCheck || supported;
    } catch (_) {
      return false;
    }
  }

  Future<bool> authenticateBiometric() async {
    if (kIsWeb || !biometricsEnabled) return false;
    try {
      return await _localAuth.authenticate(
        localizedReason: 'Unlock Node Cloud',
        options: const AuthenticationOptions(
          biometricOnly: false,
          stickyAuth: true,
        ),
      );
    } catch (_) {
      return false;
    }
  }

  Future<void> setBiometricsEnabled(bool val) async {
    biometricsEnabled = val;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefBio, val);
    notifyListeners();
  }

  Future<void> setLockDelay(int seconds) async {
    lockDelaySeconds = seconds;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_prefDelay, seconds);
    notifyListeners();
  }

  Future<void> setHideInRecents(bool val) async {
    hideInRecents = val;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefFlagSecure, val);
    await applyFlagSecure();
    notifyListeners();
  }

  Future<void> applyFlagSecure() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _secChannel.invokeMethod('setFlagSecure', {'secure': hideInRecents});
    } catch (_) {}
  }

  bool shouldLockOnResume(DateTime? pausedAt) {
    if (!enabled) return false;
    if (pausedAt == null) return false;
    return DateTime.now().difference(pausedAt).inSeconds >= lockDelaySeconds;
  }
}
