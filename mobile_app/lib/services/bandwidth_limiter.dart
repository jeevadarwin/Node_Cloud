import 'dart:async';
import 'dart:math';

/// Pure-Dart token-bucket bandwidth limiter (caps in KB/s; 0 = unlimited).
class BandwidthLimiter {
  int uploadLimitKbps;
  int downloadLimitKbps;

  double _upTokens = 0.0;
  double _downTokens = 0.0;
  DateTime _lastUpAt = DateTime.now();
  DateTime _lastDownAt = DateTime.now();

  static const List<int> uploadPresetsKbps = [0, 1024, 2048, 5120, 10240, 25600];
  static const List<int> downloadPresetsKbps = [0, 2048, 5120, 10240, 25600];

  BandwidthLimiter({
    this.uploadLimitKbps = 0,
    this.downloadLimitKbps = 0,
  });

  static String formatLimit(int kbps) {
    if (kbps <= 0) return 'Unlimited';
    if (kbps >= 1024) {
      final mb = kbps / 1024.0;
      return '${mb.toStringAsFixed(mb.truncateToDouble() == mb ? 0 : 1)} MB/s';
    }
    return '$kbps KB/s';
  }

  Future<void> acquireUpload(int bytes) async {
    if (uploadLimitKbps <= 0 || bytes <= 0) return;
    final rateBytesPerSec = uploadLimitKbps * 1024.0;
    final maxBurst = max(65536.0, rateBytesPerSec);
    final now = DateTime.now();
    final elapsed = now.difference(_lastUpAt).inMicroseconds / 1e6;
    _lastUpAt = now;
    _upTokens = min(maxBurst, _upTokens + elapsed * rateBytesPerSec);
    _upTokens -= bytes;
    if (_upTokens < 0) {
      final waitMs = ((-_upTokens / rateBytesPerSec) * 1000.0).ceil();
      if (waitMs > 0) {
        await Future.delayed(Duration(milliseconds: waitMs));
      }
      _lastUpAt = DateTime.now();
      _upTokens = 0.0;
    }
  }

  Future<void> acquireDownload(int bytes) async {
    if (downloadLimitKbps <= 0 || bytes <= 0) return;
    final rateBytesPerSec = downloadLimitKbps * 1024.0;
    final maxBurst = max(65536.0, rateBytesPerSec);
    final now = DateTime.now();
    final elapsed = now.difference(_lastDownAt).inMicroseconds / 1e6;
    _lastDownAt = now;
    _downTokens = min(maxBurst, _downTokens + elapsed * rateBytesPerSec);
    _downTokens -= bytes;
    if (_downTokens < 0) {
      final waitMs = ((-_downTokens / rateBytesPerSec) * 1000.0).ceil();
      if (waitMs > 0) {
        await Future.delayed(Duration(milliseconds: waitMs));
      }
      _lastDownAt = DateTime.now();
      _downTokens = 0.0;
    }
  }
}
