import 'package:flutter_test/flutter_test.dart';
import 'package:local_cloud_app/services/bandwidth_limiter.dart';
import 'package:local_cloud_app/services/transfer_queue.dart';

void main() {
  test('computeRetryDelay produces bounded exponential backoff 2..32s', () {
    expect(computeRetryDelay(1).inSeconds, 2);
    expect(computeRetryDelay(2).inSeconds, 4);
    expect(computeRetryDelay(3).inSeconds, 8);
    expect(computeRetryDelay(4).inSeconds, 16);
    expect(computeRetryDelay(5).inSeconds, 32);
    expect(computeRetryDelay(99).inSeconds, 32);
  });

  test('hasSourceFileChanged detects size or mtime changes accurately', () {
    expect(hasSourceFileChanged(1000, 50000, 1000, 50000), isFalse);
    expect(hasSourceFileChanged(1000, 50000, 1024, 50000), isTrue);
    expect(hasSourceFileChanged(1000, 50000, 1000, 50001), isTrue);
    expect(hasSourceFileChanged(0, 0, 1000, 50000), isFalse);
  });

  test('BandwidthLimiter formats limits and allows zero-limit pass-through', () async {
    final limiter = BandwidthLimiter(uploadLimitKbps: 0, downloadLimitKbps: 2048);
    expect(BandwidthLimiter.formatLimit(0), 'Unlimited');
    expect(BandwidthLimiter.formatLimit(1024), '1 MB/s');
    expect(BandwidthLimiter.formatLimit(5120), '5 MB/s');

    final sw = Stopwatch()..start();
    await limiter.acquireUpload(65536);
    sw.stop();
    expect(sw.elapsedMilliseconds, lessThan(100));
  });
}
