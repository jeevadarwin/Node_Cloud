import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api_client.dart';
import 'bandwidth_limiter.dart';
import 'endpoint_manager.dart';

Duration computeRetryDelay(int attempt, {int jitterMs = 0}) {
  final clamped = attempt.clamp(1, 5);
  final baseSec = 1 << clamped; // 2, 4, 8, 16, 32
  return Duration(seconds: baseSec, milliseconds: jitterMs.clamp(0, 999));
}

bool hasSourceFileChanged(
  int expectedSize,
  int expectedModifiedMs,
  int actualSize,
  int actualModifiedMs,
) {
  if (expectedSize <= 0 || expectedModifiedMs <= 0) return false;
  return expectedSize != actualSize || expectedModifiedMs != actualModifiedMs;
}

Future<String> computeFileSha256InIsolate(String filePath) async {
  return Isolate.run(() async {
    final file = File(filePath);
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString();
  });
}

class TransferTask {
  final String id;
  final String drive;
  final String relDir;
  final String localPath;
  final String filename;
  int totalBytes;
  final String kind; // 'file' | 'photo'
  final bool isVideo;

  int sourceSizeBytes;
  int sourceModifiedMs;
  String sha256;
  bool sha256Verified;
  bool didIntegrityRestart;

  int bytesSent;
  String status; // queued | running | paused | waitingSchedule | retrying | failed | completed | skipped | conflict | cancelled
  String? uploadId;
  String conflictMode; // fail | rename | overwrite
  String? errorMessage;
  String? statusNote;
  String? conflictPath;
  int conflictExistingSize;

  int retryAttempt;
  static const int maxRetries = 5;
  DateTime? nextRetryAt;
  double bytesPerSecond;
  int? etaSeconds;
  bool userPaused;

  TransferTask({
    required this.id,
    required this.drive,
    required this.relDir,
    required this.localPath,
    required this.filename,
    required this.totalBytes,
    this.kind = 'file',
    this.isVideo = false,
    this.sourceSizeBytes = 0,
    this.sourceModifiedMs = 0,
    this.sha256 = '',
    this.sha256Verified = false,
    this.didIntegrityRestart = false,
    this.bytesSent = 0,
    this.status = 'queued',
    this.uploadId,
    this.conflictMode = 'fail',
    this.errorMessage,
    this.statusNote,
    this.conflictPath,
    this.conflictExistingSize = 0,
    this.retryAttempt = 0,
    this.nextRetryAt,
    this.bytesPerSecond = 0.0,
    this.etaSeconds,
    this.userPaused = false,
  });

  double get progress =>
      totalBytes > 0 ? (bytesSent / totalBytes).clamp(0.0, 1.0) : 0.0;

  Map<String, dynamic> toJson() => {
    'id': id,
    'drive': drive,
    'relDir': relDir,
    'localPath': localPath,
    'filename': filename,
    'totalBytes': totalBytes,
    'kind': kind,
    'isVideo': isVideo,
    'sourceSizeBytes': sourceSizeBytes,
    'sourceModifiedMs': sourceModifiedMs,
    'sha256': sha256,
    'sha256Verified': sha256Verified,
    'didIntegrityRestart': didIntegrityRestart,
    'bytesSent': bytesSent,
    'status': status,
    'uploadId': uploadId,
    'conflictMode': conflictMode,
    'errorMessage': errorMessage,
    'statusNote': statusNote,
    'conflictPath': conflictPath,
    'conflictExistingSize': conflictExistingSize,
    'retryAttempt': retryAttempt,
    'userPaused': userPaused,
  };

  factory TransferTask.fromJson(Map<String, dynamic> j) => TransferTask(
    id: j['id'] as String,
    drive: j['drive'] as String,
    relDir: (j['relDir'] as String?) ?? '',
    localPath: j['localPath'] as String,
    filename: j['filename'] as String,
    totalBytes: (j['totalBytes'] as num?)?.toInt() ?? 0,
    kind: (j['kind'] as String?) ?? 'file',
    isVideo: (j['isVideo'] as bool?) ?? false,
    sourceSizeBytes:
        (j['sourceSizeBytes'] as num?)?.toInt() ??
        (j['totalBytes'] as num?)?.toInt() ??
        0,
    sourceModifiedMs: (j['sourceModifiedMs'] as num?)?.toInt() ?? 0,
    sha256: (j['sha256'] as String?) ?? '',
    sha256Verified: j['sha256Verified'] == true,
    didIntegrityRestart: j['didIntegrityRestart'] == true,
    bytesSent: (j['bytesSent'] as num?)?.toInt() ?? 0,
    status: (j['status'] as String?) ?? 'queued',
    uploadId: j['uploadId'] as String?,
    conflictMode: (j['conflictMode'] as String?) ?? 'fail',
    errorMessage: j['errorMessage'] as String?,
    statusNote: j['statusNote'] as String?,
    conflictPath: j['conflictPath'] as String?,
    conflictExistingSize: (j['conflictExistingSize'] as num?)?.toInt() ?? 0,
    retryAttempt: (j['retryAttempt'] as num?)?.toInt() ?? 0,
    userPaused: j['userPaused'] == true,
  );
}

class TransferHistoryRecord {
  final String id;
  final String filename;
  final String drive;
  final String relDir;
  final String localPath;
  final String kind;
  final bool isVideo;
  final int totalBytes;
  final double avgBytesPerSec;
  final bool sha256Verified;
  final String status; // completed | failed | cancelled
  final String? errorMessage;
  final String finishedAt;

  TransferHistoryRecord({
    required this.id,
    required this.filename,
    required this.drive,
    required this.relDir,
    required this.localPath,
    required this.kind,
    required this.isVideo,
    required this.totalBytes,
    required this.avgBytesPerSec,
    required this.sha256Verified,
    required this.status,
    this.errorMessage,
    required this.finishedAt,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'filename': filename,
    'drive': drive,
    'relDir': relDir,
    'localPath': localPath,
    'kind': kind,
    'isVideo': isVideo,
    'totalBytes': totalBytes,
    'avgBytesPerSec': avgBytesPerSec,
    'sha256Verified': sha256Verified,
    'status': status,
    'errorMessage': errorMessage,
    'finishedAt': finishedAt,
  };

  factory TransferHistoryRecord.fromJson(Map<String, dynamic> j) =>
      TransferHistoryRecord(
        id: (j['id'] as String?) ?? '',
        filename: (j['filename'] as String?) ?? '',
        drive: (j['drive'] as String?) ?? '',
        relDir: (j['relDir'] as String?) ?? '',
        localPath: (j['localPath'] as String?) ?? '',
        kind: (j['kind'] as String?) ?? 'file',
        isVideo: j['isVideo'] == true,
        totalBytes: (j['totalBytes'] as num?)?.toInt() ?? 0,
        avgBytesPerSec: ((j['avgBytesPerSec'] as num?) ?? 0.0).toDouble(),
        sha256Verified: j['sha256Verified'] == true,
        status: (j['status'] as String?) ?? 'completed',
        errorMessage: j['errorMessage'] as String?,
        finishedAt: (j['finishedAt'] as String?) ?? '',
      );
}

class TransferQueueService extends ChangeNotifier {
  static const String _legacyPrefKey = 'nodecloud_transfer_queue_v1';
  static const String _v2FileName = 'nodecloud_transfers_v2.json';
  static const MethodChannel _deviceChannel = MethodChannel(
    'com.nodecloud/device_state',
  );
  static const int resumableThresholdBytes = 2 * 1024 * 1024; // 2 MB
  static const int _maxHistory = 200;

  final CloudApiClient api;
  final Future<void> Function(TransferTask task)? onTaskCompleted;
  final Future<String?> Function(TransferTask task)? onConflictPrompt;

  final BandwidthLimiter limiter = BandwidthLimiter();
  final List<TransferTask> tasks = [];
  final List<TransferHistoryRecord> history = [];

  int maxConcurrentTransfers = 2; // 1 | 2 | 3
  bool chargingOnly = false;
  String networkPolicy = 'any'; // any | wifi_only
  bool _overrideScheduleOnce = false;
  String? scheduleReason;

  String? persistenceError;
  bool hasUnsavedChanges = false;

  int _activeWorkers = 0;
  bool _dispatching = false;
  bool _disposed = false;
  final Set<String> _runningIds = {};
  final Map<String, Timer> _retryTimers = {};
  Timer? _schedulePollTimer;
  Timer? _countdownTimer;
  late RouteMode _lastObservedRouteMode;
  late String _lastObservedBaseUrl;
  final Future<Map<String, dynamic>> Function()? debugDeviceStateFn;

  final List<(DateTime, int)> _speedSamples = [];
  double bytesPerSecond = 0.0;

  @visibleForTesting
  int get debugRetryTimerCount => _retryTimers.length;

  @override
  void notifyListeners() {
    if (!_disposed) {
      super.notifyListeners();
    }
  }

  TransferQueueService({
    required this.api,
    this.onTaskCompleted,
    this.onConflictPrompt,
    @visibleForTesting this.debugDeviceStateFn,
  }) {
    api.bandwidthLimiter = limiter;
    _lastObservedRouteMode = api.endpointManager.routeMode;
    _lastObservedBaseUrl = api.endpointManager.activeBaseUrl;
    api.endpointManager.addListener(_onEndpointRouteChanged);
  }

  void _onEndpointRouteChanged() {
    if (_disposed) return;
    final em = api.endpointManager;
    if (em.isSwitching) return;
    final newMode = em.routeMode;
    final newBase = em.activeBaseUrl;
    final switched =
        newMode != RouteMode.offline &&
        (newMode != _lastObservedRouteMode || newBase != _lastObservedBaseUrl);
    _lastObservedRouteMode = newMode;
    _lastObservedBaseUrl = newBase;
    if (switched) {
      unawaited(_resumeOnRouteRecovery());
    }
  }

  Future<void> _resumeOnRouteRecovery() async {
    if (_disposed) return;
    bool changed = false;
    for (final t in tasks) {
      final isRetrying = t.status == 'retrying';
      final isWaiting = t.status == 'waitingSchedule';
      final isAutoPaused =
          t.status == 'paused' &&
          !t.userPaused &&
          t.errorMessage != 'Paused: authentication required';
      if (isRetrying || isWaiting || isAutoPaused) {
        _retryTimers.remove(t.id)?.cancel();
        t.status = 'queued';
        t.nextRetryAt = null;
        t.errorMessage = null;
        t.retryAttempt = 0;
        changed = true;
      }
    }
    if (!tasks.any((t) => t.status == 'retrying')) {
      _countdownTimer?.cancel();
      _countdownTimer = null;
    }
    if (changed) {
      notifyListeners();
      await _save();
      await _dispatch();
    }
  }

  List<TransferTask> get activeTasks => tasks
      .where((t) => t.status != 'completed' && t.status != 'cancelled')
      .toList();

  int get activeTransferCount => tasks
      .where(
        (t) => const {
          'queued',
          'running',
          'retrying',
          'waitingSchedule',
        }.contains(t.status),
      )
      .length;

  int get totalBytesAll => aggregateTotalBytes;
  int get sentBytesAll => aggregateTransferredBytes;

  int get aggregateTotalBytes => tasks
      .where(
        (t) => const {
          'queued',
          'running',
          'retrying',
          'waitingSchedule',
        }.contains(t.status),
      )
      .fold(0, (s, t) => s + t.totalBytes);

  int get aggregateTransferredBytes => tasks
      .where(
        (t) => const {
          'queued',
          'running',
          'retrying',
          'waitingSchedule',
        }.contains(t.status),
      )
      .fold(0, (s, t) => s + t.bytesSent);

  double get aggregateProgress {
    final tot = aggregateTotalBytes;
    if (tot <= 0) return 0.0;
    return (aggregateTransferredBytes / tot).clamp(0.0, 1.0);
  }

  int? get aggregateEtaSeconds {
    if (bytesPerSecond <= 1) return null;
    final rem = (aggregateTotalBytes - aggregateTransferredBytes).clamp(
      0,
      aggregateTotalBytes,
    );
    return (rem / bytesPerSecond).ceil();
  }

  String get formattedSpeed => formatBytesPerSec(bytesPerSecond);

  String get formattedEta {
    final eta = aggregateEtaSeconds;
    if (eta == null) return '';
    if (eta < 60) return '${eta}s left';
    final m = eta ~/ 60;
    final s = eta % 60;
    return '${m}m ${s}s left';
  }

  static String formatBytesPerSec(double bps) {
    if (bps <= 0) return '';
    if (bps >= 1024 * 1024) {
      return '${(bps / (1024 * 1024)).toStringAsFixed(1)} MB/s';
    }
    if (bps >= 1024) {
      return '${(bps / 1024).round()} KB/s';
    }
    return '${bps.round()} B/s';
  }

  void _recordThroughput(int deltaBytes, [TransferTask? task]) {
    if (deltaBytes <= 0) return;
    final now = DateTime.now();
    _speedSamples.add((now, deltaBytes));
    final cutoff = now.subtract(const Duration(seconds: 3));
    _speedSamples.removeWhere((s) => s.$1.isBefore(cutoff));
    final total = _speedSamples.fold<int>(0, (sum, s) => sum + s.$2);
    final elapsedMs = _speedSamples.isEmpty
        ? 1000
        : max(250, now.difference(_speedSamples.first.$1).inMilliseconds);
    final instant = total * 1000.0 / elapsedMs;
    bytesPerSecond = bytesPerSecond <= 0
        ? instant
        : (bytesPerSecond * 0.65 + instant * 0.35);
    if (task != null) {
      task.bytesPerSecond = bytesPerSecond;
      if (bytesPerSecond > 1) {
        final rem = (task.totalBytes - task.bytesSent).clamp(
          0,
          task.totalBytes,
        );
        task.etaSeconds = (rem / bytesPerSecond).ceil();
      }
    }
  }

  Future<File?> _v2StorageFile() async {
    if (kIsWeb) return null;
    final docs = await getApplicationDocumentsDirectory();
    return File('${docs.path}/$_v2FileName');
  }

  Future<void> init() async {
    try {
      if (!kIsWeb) {
        final f = await _v2StorageFile();
        if (f != null && await f.exists()) {
          await _loadPayloadJson(await f.readAsString());
        } else {
          // Migrate legacy SharedPreferences queue once
          final prefs = await SharedPreferences.getInstance();
          final legacyRaw = prefs.getString(_legacyPrefKey);
          if (legacyRaw != null && legacyRaw.isNotEmpty) {
            final list = jsonDecode(legacyRaw) as List<dynamic>;
            tasks.clear();
            for (final item in list) {
              final t = TransferTask.fromJson(
                Map<String, dynamic>.from(item as Map),
              );
              if (t.status == 'running' || t.status == 'retrying') {
                t.status = 'queued';
              }
              if (t.status != 'completed') tasks.add(t);
            }
            await _save();
            await prefs.remove(_legacyPrefKey);
          }
        }
      } else {
        final prefs = await SharedPreferences.getInstance();
        final raw = prefs.getString(_v2FileName);
        if (raw != null && raw.isNotEmpty) {
          await _loadPayloadJson(raw);
        }
      }
    } catch (e) {
      persistenceError = 'Failed to load saved transfers: $e';
    }

    _schedulePollTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (tasks.any((t) => t.status == 'waitingSchedule')) {
        unawaited(_dispatch());
      }
    });

    notifyListeners();
    unawaited(_dispatch());
  }

  Future<void> _loadPayloadJson(String raw) async {
    final map = jsonDecode(raw) as Map<String, dynamic>;
    final cfg = (map['settings'] as Map<String, dynamic>?) ?? {};
    maxConcurrentTransfers =
        ((cfg['maxConcurrentTransfers'] as num?)?.toInt() ?? 2).clamp(1, 3);
    chargingOnly = cfg['chargingOnly'] == true;
    networkPolicy = (cfg['networkPolicy'] as String?) ?? 'any';
    api.uploadWifiOnly = networkPolicy == 'wifi_only';
    limiter.uploadLimitKbps = (cfg['uploadLimitKbps'] as num?)?.toInt() ?? 0;
    limiter.downloadLimitKbps =
        (cfg['downloadLimitKbps'] as num?)?.toInt() ?? 0;

    tasks.clear();
    for (final item in (map['tasks'] as List<dynamic>? ?? [])) {
      final t = TransferTask.fromJson(Map<String, dynamic>.from(item as Map));
      if (t.status == 'running' || t.status == 'retrying') {
        t.status = 'queued';
      }
      if (t.status != 'completed' && t.status != 'cancelled') {
        tasks.add(t);
      }
    }
    history.clear();
    for (final item in (map['history'] as List<dynamic>? ?? [])) {
      history.add(
        TransferHistoryRecord.fromJson(Map<String, dynamic>.from(item as Map)),
      );
    }
  }

  Future<void> _save() async {
    final payload = jsonEncode({
      'settings': {
        'maxConcurrentTransfers': maxConcurrentTransfers,
        'chargingOnly': chargingOnly,
        'networkPolicy': networkPolicy,
        'uploadLimitKbps': limiter.uploadLimitKbps,
        'downloadLimitKbps': limiter.downloadLimitKbps,
      },
      'tasks': tasks
          .where((t) => t.status != 'completed' && t.status != 'cancelled')
          .map((t) => t.toJson())
          .toList(),
      'history': history.take(_maxHistory).map((h) => h.toJson()).toList(),
    });
    try {
      if (kIsWeb) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_v2FileName, payload);
      } else {
        final f = await _v2StorageFile();
        if (f != null) {
          final tmp = File('${f.path}.tmp');
          final bak = File('${f.path}.bak');
          await tmp.writeAsString(payload, flush: true);
          if (await f.exists()) {
            try {
              await f.copy(bak.path);
            } catch (_) {}
          }
          await tmp.rename(f.path);
        }
      }
      persistenceError = null;
      hasUnsavedChanges = false;
    } catch (e) {
      persistenceError = 'Could not save transfer state: $e';
      hasUnsavedChanges = true;
      notifyListeners();
    }
  }

  Future<void> retrySave() async {
    await _save();
    notifyListeners();
  }

  Future<void> updateSettings({
    int? maxConcurrent,
    bool? onlyCharging,
    String? netPolicy,
    int? uploadKbps,
    int? downloadKbps,
  }) async {
    if (maxConcurrent != null) {
      maxConcurrentTransfers = maxConcurrent.clamp(1, 3);
    }
    if (onlyCharging != null) chargingOnly = onlyCharging;
    if (netPolicy != null) {
      networkPolicy = netPolicy;
      api.uploadWifiOnly = netPolicy == 'wifi_only';
    }
    if (uploadKbps != null) limiter.uploadLimitKbps = uploadKbps;
    if (downloadKbps != null) limiter.downloadLimitKbps = downloadKbps;
    await _save();
    notifyListeners();
    unawaited(_dispatch());
  }

  void transferNowAnyway() {
    _overrideScheduleOnce = true;
    scheduleReason = null;
    for (final t in tasks) {
      if (t.status == 'waitingSchedule') t.status = 'queued';
    }
    notifyListeners();
    unawaited(_dispatch());
  }

  void onAppResume() {
    unawaited(_dispatch());
  }

  Future<Map<String, dynamic>> _getDeviceState() async {
    if (debugDeviceStateFn != null) {
      return debugDeviceStateFn!();
    }
    if (kIsWeb || !Platform.isAndroid) {
      return {'isCharging': true, 'networkType': 'ethernet'};
    }
    try {
      final res = await _deviceChannel.invokeMapMethod<String, dynamic>(
        'getDeviceTransferState',
      );
      return res ?? {'isCharging': false, 'networkType': 'none'};
    } catch (_) {
      return {'isCharging': true, 'networkType': 'wifi'};
    }
  }

  Future<String?> _checkScheduleBlockReason() async {
    if (_overrideScheduleOnce) return null;
    if (!chargingOnly && networkPolicy != 'wifi_only') return null;

    final st = await _getDeviceState();
    final isCharging = st['isCharging'] == true;
    final net = (st['networkType'] as String?) ?? 'none';
    final wifiOk = net == 'wifi' || net == 'ethernet';

    final needCharger = chargingOnly && !isCharging;
    final needWifi = networkPolicy == 'wifi_only' && !wifiOk;

    if (needCharger && needWifi) return 'Waiting for Wi-Fi & charger';
    if (needCharger) return 'Waiting for charger';
    if (needWifi) return 'Waiting for Wi-Fi';
    return null;
  }

  Future<void> enqueuePaths({
    required String drive,
    required String relDir,
    required List<String> paths,
    String kind = 'file',
    bool isVideo = false,
    String conflictMode = 'fail',
  }) => enqueueFiles(
    drive: drive,
    relDir: relDir,
    localPaths: paths,
    kind: kind,
    conflictMode: conflictMode,
  );

  Future<void> cancelAll() async {
    for (final id in tasks.map((e) => e.id).toList()) {
      await cancelTask(id);
    }
  }

  Future<void> enqueueFiles({
    required String drive,
    required String relDir,
    required List<String> localPaths,
    String kind = 'file',
    String conflictMode = 'fail',
  }) async {
    for (final p in localPaths) {
      final f = File(p);
      if (!await f.exists()) continue;
      final stat = await f.stat();
      final name = p.split(Platform.pathSeparator).last;
      final low = name.toLowerCase();
      final isVid =
          low.endsWith('.mp4') ||
          low.endsWith('.mov') ||
          low.endsWith('.mkv') ||
          low.endsWith('.webm') ||
          low.endsWith('.avi') ||
          low.endsWith('.m4v');
      tasks.add(
        TransferTask(
          id: '${DateTime.now().microsecondsSinceEpoch}_${tasks.length}',
          drive: drive,
          relDir: relDir,
          localPath: p,
          filename: name,
          totalBytes: stat.size,
          sourceSizeBytes: stat.size,
          sourceModifiedMs: stat.modified.millisecondsSinceEpoch,
          kind: kind,
          isVideo: isVid,
          conflictMode: conflictMode,
        ),
      );
    }
    await _save();
    notifyListeners();
    unawaited(_dispatch());
  }

  void pauseAllForAuth() {
    bool changed = false;
    for (final t in tasks) {
      if (t.status == 'uploading' ||
          t.status == 'queued' ||
          t.status == 'retrying') {
        _retryTimers.remove(t.id)?.cancel();
        t.status = 'paused';
        t.errorMessage = 'Paused: authentication required';
        t.nextRetryAt = null;
        changed = true;
      }
    }
    if (changed) {
      notifyListeners();
      unawaited(_save());
    }
  }

  void resumePausedByAuth() {
    if (api.isAuthSuspended) return;
    bool changed = false;
    for (final t in tasks) {
      if (t.status == 'paused' &&
          t.errorMessage == 'Paused: authentication required') {
        t.status = 'queued';
        t.errorMessage = null;
        t.retryAttempt = 0;
        t.nextRetryAt = null;
        changed = true;
      }
    }
    if (changed) {
      notifyListeners();
      unawaited(_save());
      unawaited(_dispatch());
    }
  }

  void pauseTask(String id) {
    final t = tasks.firstWhere(
      (e) => e.id == id,
      orElse: () => throw StateError('not found'),
    );
    _retryTimers.remove(id)?.cancel();
    t.userPaused = true;
    t.status = 'paused';
    t.nextRetryAt = null;
    notifyListeners();
    unawaited(_save());
  }

  void resumeTask(String id) {
    final t = tasks.firstWhere(
      (e) => e.id == id,
      orElse: () => throw StateError('not found'),
    );
    _retryTimers.remove(id)?.cancel();
    t.userPaused = false;
    t.status = 'queued';
    t.errorMessage = null;
    t.retryAttempt = 0;
    t.nextRetryAt = null;
    notifyListeners();
    unawaited(_save());
    unawaited(_dispatch());
  }

  void retryFromHistory(TransferHistoryRecord rec) {
    if (rec.localPath.isEmpty) return;
    unawaited(
      enqueueFiles(
        drive: rec.drive,
        relDir: rec.relDir,
        localPaths: [rec.localPath],
        kind: rec.kind,
      ),
    );
  }

  Future<void> cancelTask(String id) async {
    final idx = tasks.indexWhere((e) => e.id == id);
    if (idx < 0) return;
    _retryTimers.remove(id)?.cancel();
    final t = tasks.removeAt(idx);
    t.status = 'cancelled';
    if (t.uploadId != null && t.uploadId!.isNotEmpty) {
      await api.cancelResumableUpload(t.uploadId!);
    }
    _appendHistory(t, status: 'cancelled');
    notifyListeners();
    await _save();
  }

  Future<void> clearHistory() async {
    history.clear();
    notifyListeners();
    await _save();
  }

  void _appendHistory(
    TransferTask t, {
    required String status,
    double avgBps = 0.0,
  }) {
    history.insert(
      0,
      TransferHistoryRecord(
        id: t.id,
        filename: t.filename,
        drive: t.drive,
        relDir: t.relDir,
        localPath: t.localPath,
        kind: t.kind,
        isVideo: t.isVideo,
        totalBytes: t.totalBytes,
        avgBytesPerSec: avgBps,
        sha256Verified: t.sha256Verified,
        status: status,
        errorMessage: t.errorMessage,
        finishedAt: DateTime.now().toIso8601String(),
      ),
    );
    if (history.length > _maxHistory) {
      history.removeRange(_maxHistory, history.length);
    }
  }

  Future<void> _dispatch() async {
    if (_dispatching) return;
    _dispatching = true;
    try {
      final blockReason = await _checkScheduleBlockReason();
      if (blockReason != null) {
        scheduleReason = blockReason;
        bool changed = false;
        for (final t in tasks) {
          if (t.status == 'queued') {
            t.status = 'waitingSchedule';
            changed = true;
          }
        }
        if (changed) notifyListeners();
        return;
      }
      scheduleReason = null;
      for (final t in tasks) {
        if (t.status == 'waitingSchedule') t.status = 'queued';
      }

      while (_activeWorkers < maxConcurrentTransfers) {
        final next = tasks.cast<TransferTask?>().firstWhere(
          (t) =>
              t != null && t.status == 'queued' && !_runningIds.contains(t.id),
          orElse: () => null,
        );
        if (next == null) break;
        _activeWorkers++;
        _runningIds.add(next.id);
        unawaited(_runWorker(next));
      }
    } finally {
      _dispatching = false;
    }
  }

  Future<void> _runWorker(TransferTask task) async {
    final startedAt = DateTime.now();
    try {
      await _processTask(task);
    } finally {
      _activeWorkers = max(0, _activeWorkers - 1);
      _runningIds.remove(task.id);
      if (task.status == 'completed') {
        final elapsed = max(
          1,
          DateTime.now().difference(startedAt).inMilliseconds,
        );
        final avgBps = task.totalBytes * 1000.0 / elapsed;
        _appendHistory(task, status: 'completed', avgBps: avgBps);
        tasks.removeWhere((e) => e.id == task.id);
      } else if (task.status == 'failed') {
        _appendHistory(task, status: 'failed');
      } else if (task.status == 'skipped') {
        _appendHistory(task, status: 'skipped');
        tasks.removeWhere((e) => e.id == task.id);
      }
      if (!tasks.any(
        (t) => const {'queued', 'running', 'retrying'}.contains(t.status),
      )) {
        _overrideScheduleOnce = false;
        bytesPerSecond = 0.0;
        _speedSamples.clear();
      }
      await _save();
      notifyListeners();
      unawaited(_dispatch());
    }
  }

  bool _isTransientError(Object e) {
    if (e is SocketException ||
        e is TimeoutException ||
        e is HandshakeException ||
        e is HttpException ||
        e is TlsException ||
        e is http.ClientException) {
      return true;
    }
    if (e is HttpStatusException) {
      return e.statusCode >= 500 && e.statusCode <= 504;
    }
    return false;
  }

  void _scheduleTaskRetry(TransferTask task, Object e) {
    if (task.retryAttempt >= TransferTask.maxRetries) {
      task.status = 'failed';
      task.errorMessage = '$e (after ${TransferTask.maxRetries} retries)';
      task.nextRetryAt = null;
      return;
    }
    task.retryAttempt++;
    final jitter = Random().nextInt(600);
    final delay = computeRetryDelay(task.retryAttempt, jitterMs: jitter);
    task.status = 'retrying';
    task.nextRetryAt = DateTime.now().add(delay);
    task.errorMessage = '$e';
    _countdownTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (!tasks.any((t) => t.status == 'retrying')) {
        _countdownTimer?.cancel();
        _countdownTimer = null;
      } else {
        notifyListeners();
      }
    });
    _retryTimers[task.id]?.cancel();
    _retryTimers[task.id] = Timer(delay, () {
      if (task.status == 'retrying') {
        task.status = 'queued';
        task.nextRetryAt = null;
        notifyListeners();
        unawaited(_dispatch());
      }
    });
  }

  Future<void> _processTask(TransferTask task) async {
    task.status = 'running';
    task.errorMessage = null;
    if (task.kind == 'photo' ||
        task.isVideo ||
        task.relDir.toLowerCase().split('/').contains('photos')) {
      task.conflictMode = 'rename';
    }
    notifyListeners();

    final file = File(task.localPath);
    if (!await file.exists()) {
      task.status = 'failed';
      task.errorMessage = 'Source file no longer exists on device';
      return;
    }

    final stat = await file.stat();
    if (hasSourceFileChanged(
      task.sourceSizeBytes,
      task.sourceModifiedMs,
      stat.size,
      stat.modified.millisecondsSinceEpoch,
    )) {
      if (task.uploadId != null && task.uploadId!.isNotEmpty) {
        await api.cancelResumableUpload(task.uploadId!);
      }
      task.uploadId = null;
      task.bytesSent = 0;
      task.totalBytes = stat.size;
      task.sourceSizeBytes = stat.size;
      task.sourceModifiedMs = stat.modified.millisecondsSinceEpoch;
      task.sha256 = '';
      task.statusNote = 'Source file changed — restarted from 0%';
      notifyListeners();
    }

    if (task.sha256.isEmpty && !kIsWeb) {
      task.sha256 = await computeFileSha256InIsolate(task.localPath);
      await _save();
    }

    try {
      // Always use the resumable signed endpoint. Android's streaming
      // multipart signatures can be rejected by the server even after the
      // entire small-file body has been sent, which previously failed photos
      // and videos below the resumable threshold.
      final duplicateSkipped = await _uploadChunked(task);

      task.status = duplicateSkipped ? 'skipped' : 'completed';
      task.statusNote = duplicateSkipped
          ? 'Already in storage — duplicate skipped'
          : task.statusNote;
      task.errorMessage = null;
      task.bytesSent = task.totalBytes;
      task.retryAttempt = 0;
      task.nextRetryAt = null;
      if (!duplicateSkipped && onTaskCompleted != null) {
        await onTaskCompleted!(task);
      }
    } on InsufficientStorageException catch (ise) {
      task.status = 'failed';
      task.errorMessage = ise.message;
    } on HashMismatchException catch (hme) {
      if (!task.didIntegrityRestart) {
        task.didIntegrityRestart = true;
        if (task.uploadId != null && task.uploadId!.isNotEmpty) {
          await api.cancelResumableUpload(task.uploadId!);
        }
        task.uploadId = null;
        task.bytesSent = 0;
        task.status = 'queued';
        task.statusNote = 'Checksum mismatch — restarting from 0%';
      } else {
        task.status = 'failed';
        task.errorMessage = hme.message;
      }
    } on FileConflictException catch (ce) {
      task.status = 'conflict';
      task.conflictPath = ce.path;
      task.conflictExistingSize = ce.existingSize;
      if (onConflictPrompt != null) {
        final action = await onConflictPrompt!(task);
        if (action == 'overwrite' || action == 'rename') {
          task.conflictMode = action!;
          task.status = 'queued';
        } else if (action == 'skip') {
          task.status = 'skipped';
          task.statusNote = 'Skipped because the file already exists';
          task.errorMessage = null;
        } else {
          task.status = 'paused';
        }
      }
    } catch (e) {
      if (task.status == 'paused' || task.status == 'cancelled') return;
      if (_isTransientError(e)) {
        _scheduleTaskRetry(task, e);
      } else {
        task.status = 'failed';
        task.errorMessage = e.toString();
      }
    }
  }

  Future<bool> _uploadChunked(TransferTask task) async {
    int chunkSize = resumableThresholdBytes;
    if (task.uploadId == null || task.uploadId!.isEmpty) {
      final initRes = await api.initResumableUpload(
        drive: task.drive,
        relDir: task.relDir,
        filename: task.filename,
        totalBytes: task.totalBytes,
        sha256Expected: task.sha256,
        conflictMode: task.conflictMode,
        sourceMtimeMs: task.sourceModifiedMs,
      );
      if (initRes['already_exists'] == true) {
        task.bytesSent = task.totalBytes;
        task.sha256Verified = true;
        return true;
      }
      task.uploadId = initRes['upload_id'] as String;
      chunkSize = (initRes['chunk_size'] as int?) ?? resumableThresholdBytes;
      task.bytesSent = (initRes['received_bytes'] as int?) ?? 0;
      await _save();
    } else {
      try {
        final st = await api.getResumableUploadStatus(task.uploadId!);
        task.bytesSent = (st['received_bytes'] as int?) ?? task.bytesSent;
      } catch (_) {
        task.uploadId = null;
        return _uploadChunked(task);
      }
    }

    final file = File(task.localPath);
    final raf = await file.open(mode: FileMode.read);
    const subChunkBytes = 65536; // 64 KB pacing granularity
    try {
      while (task.bytesSent < task.totalBytes) {
        if (task.status != 'running') return false;
        final offset = task.bytesSent;
        final toRead = min(chunkSize, task.totalBytes - offset);
        await raf.setPosition(offset);

        // Read & pace in 64 KB sub-chunks when upload limit is active
        final chunkBuf = BytesBuilder(copy: false);
        int readSoFar = 0;
        while (readSoFar < toRead) {
          if (task.status != 'running') return false;
          final step = min(subChunkBytes, toRead - readSoFar);
          final part = await raf.read(step);
          if (part.isEmpty) break;
          await limiter.acquireUpload(part.length);
          chunkBuf.add(part);
          readSoFar += part.length;
        }
        final bytes = chunkBuf.takeBytes();
        if (bytes.isEmpty) break;

        final res = await api.sendResumableChunk(task.uploadId!, offset, bytes);
        final newRec =
            (res['received_bytes'] as int?) ?? (offset + bytes.length);
        final delta = newRec - task.bytesSent;
        task.bytesSent = newRec;
        _recordThroughput(delta, task);
        await _save();
        notifyListeners();
      }
    } finally {
      await raf.close();
    }

    if (task.status != 'running') return false;
    final doneRes = await api.completeResumableUpload(
      task.uploadId!,
      sha256Expected: task.sha256,
    );
    task.sha256Verified = doneRes['verified'] == true || task.sha256.isNotEmpty;
    return doneRes['already_exists'] == true || doneRes['status'] == 'skipped';
  }

  @override
  void dispose() {
    _disposed = true;
    api.endpointManager.removeListener(_onEndpointRouteChanged);
    _schedulePollTimer?.cancel();
    _countdownTimer?.cancel();
    for (final t in _retryTimers.values) {
      t.cancel();
    }
    _retryTimers.clear();
    super.dispose();
  }
}
