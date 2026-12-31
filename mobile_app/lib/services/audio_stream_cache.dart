import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

/// Bounded-size local disk cache for streamed audio tracks and next-track prefetch.
class AudioStreamCache {
  static const int defaultMaxBytes = 250 * 1024 * 1024; // 250 MB
  static const int defaultMaxFileBytes = 45 * 1024 * 1024; // 45 MB

  final int maxBytes;
  final int maxFileBytes;
  final Directory? cacheDirOverride;
  final Map<String, Future<File?>> _inFlight = {};
  Directory? _resolvedDir;

  AudioStreamCache({
    this.maxBytes = defaultMaxBytes,
    this.maxFileBytes = defaultMaxFileBytes,
    this.cacheDirOverride,
  });

  static String buildKey({
    required String serverId,
    required String drive,
    required String relPath,
    required String qualityTag,
  }) {
    final digest = sha256
        .convert(utf8.encode('$serverId|$drive|$relPath|$qualityTag'))
        .toString();
    final dotIdx = relPath.lastIndexOf('.');
    final rawExt = dotIdx >= 0 ? relPath.substring(dotIdx).toLowerCase() : '.bin';
    final safeExt = RegExp(r'^\.[a-z0-9]{1,8}$').hasMatch(rawExt) ? rawExt : '.bin';
    return '$digest$safeExt';
  }

  Future<Directory?> _ensureDir() async {
    if (kIsWeb) return null;
    if (cacheDirOverride != null) {
      if (!await cacheDirOverride!.exists()) {
        await cacheDirOverride!.create(recursive: true);
      }
      _resolvedDir = cacheDirOverride;
      return _resolvedDir;
    }
    if (_resolvedDir != null) return _resolvedDir;
    try {
      final tmp = await getTemporaryDirectory();
      final dir = Directory(
        '${tmp.path}${Platform.pathSeparator}nodecloud_audio_cache',
      );
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      _resolvedDir = dir;
      return dir;
    } catch (_) {
      return null;
    }
  }

  Future<File?> getCachedFile(String key) async {
    final dir = await _ensureDir();
    if (dir == null) return null;
    final file = File('${dir.path}${Platform.pathSeparator}$key');
    if (await file.exists()) {
      final len = await file.length();
      if (len > 0) {
        unawaited(
          file.setLastModified(DateTime.now()).catchError((_) => file),
        );
        return file;
      }
      try {
        await file.delete();
      } catch (_) {}
    }
    return null;
  }

  Future<File?> downloadAndCache(
    String key,
    Uri targetUri, {
    required http.Client client,
    required Map<String, String> headers,
    Future<Map<String, String>> Function(String method, Uri uri)?
    signedHeadersProvider,
    bool Function()? isCancelled,
  }) async {
    if (kIsWeb) return null;
    final existing = await getCachedFile(key);
    if (existing != null) return existing;

    final inflight = _inFlight[key];
    if (inflight != null) return inflight;

    final fut =
        () async {
          final dir = await _ensureDir();
          if (dir == null) return null;
          final finalFile = File('${dir.path}${Platform.pathSeparator}$key');
          final tmpFile = File('${dir.path}${Platform.pathSeparator}$key.tmp');
          IOSink? sink;
          try {
            if (isCancelled?.call() == true) return null;
            final req = http.Request('GET', targetUri);
            req.headers.addAll(headers);
            if (signedHeadersProvider != null) {
              req.headers.addAll(await signedHeadersProvider('GET', targetUri));
            }
            final streamed = await client
                .send(req)
                .timeout(const Duration(seconds: 25));
            if (streamed.statusCode != 200) {
              await streamed.stream.drain<void>().catchError((_) {});
              return null;
            }
            if ((streamed.contentLength ?? 0) > maxFileBytes) {
              await streamed.stream.drain<void>().catchError((_) {});
              return null;
            }
          final activeSink = tmpFile.openWrite();
          sink = activeSink;
          int written = 0;
          StreamSubscription<List<int>>? sub;
          var aborted = false;
          final transferDone = Completer<void>();
          sub = streamed.stream.listen(
            (chunk) {
              if (aborted) return;
              if (isCancelled?.call() == true) {
                aborted = true;
                unawaited(sub?.cancel().catchError((_) {}));
                if (!transferDone.isCompleted) transferDone.complete();
                return;
              }
              written += chunk.length;
              if (written > maxFileBytes) {
                aborted = true;
                unawaited(sub?.cancel().catchError((_) {}));
                if (!transferDone.isCompleted) transferDone.complete();
                return;
              }
              activeSink.add(chunk);
            },
            onError: (Object err, StackTrace st) {
              aborted = true;
              if (!transferDone.isCompleted) transferDone.completeError(err, st);
            },
            onDone: () {
              if (!transferDone.isCompleted) transferDone.complete();
            },
            cancelOnError: true,
          );
          try {
            await transferDone.future;
          } finally {
            await sub.cancel().catchError((_) {});
          }
          if (aborted) {
            await activeSink.close();
            sink = null;
            if (await tmpFile.exists()) await tmpFile.delete();
            return null;
          }
          await activeSink.flush();
          await activeSink.close();
          sink = null;
          if (written <= 0) {
            if (await tmpFile.exists()) await tmpFile.delete();
            return null;
          }
            if (await finalFile.exists()) {
              await finalFile.delete();
            }
            final saved = await tmpFile.rename(finalFile.path);
            await evictIfNeeded();
            return saved;
          } catch (_) {
            try {
              await sink?.close();
            } catch (_) {}
            try {
              if (await tmpFile.exists()) await tmpFile.delete();
            } catch (_) {}
            return null;
          }
        }().whenComplete(() {
          _inFlight.remove(key);
        });

    _inFlight[key] = fut;
    return fut;
  }

  Future<void> evictIfNeeded() async {
    final dir = await _ensureDir();
    if (dir == null) return;
    final files = <({File file, int size, DateTime mtime})>[];
    int total = 0;
    await for (final ent in dir.list(followLinks: false)) {
      if (ent is! File || ent.path.endsWith('.tmp')) continue;
      try {
        final st = await ent.stat();
        total += st.size;
        files.add((file: ent, size: st.size, mtime: st.modified));
      } catch (_) {}
    }
    if (total <= maxBytes) return;
    files.sort((a, b) => a.mtime.compareTo(b.mtime));
    for (final item in files) {
      if (total <= maxBytes) break;
      try {
        await item.file.delete();
        total -= item.size;
      } catch (_) {}
    }
  }
}
