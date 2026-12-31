import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'api_client.dart';

class OfflineMusicService extends ChangeNotifier {
  static const int _defaultCacheCapBytes = 2048 * 1024 * 1024;

  final CloudApiClient api;
  final Directory? baseDirOverride;
  Map<String, Map<String, dynamic>> _manifest = {};
  bool downloading = false;
  bool get isDownloading => downloading;
  bool _cancelRequested = false;
  int downloadDone = 0;
  int downloadTotal = 0;
  int get activeDownloadsCount =>
      (downloadTotal - downloadDone).clamp(0, downloadTotal);
  String currentTitle = '';
  String? lastError;
  int failedCount = 0;

  OfflineMusicService({required this.api, this.baseDirOverride});

  String get _safeServerId {
    final raw = api.savedServerId.trim();
    final base = raw.isNotEmpty ? raw : 'default';
    return base.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
  }

  int get _activeProfileId => api.profileId > 0 ? api.profileId : 1;

  String compositeKeyFor(int trackId, {String? serverId, int? profileId}) {
    final srv = (serverId != null && serverId.trim().isNotEmpty)
        ? serverId.trim().replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_')
        : _safeServerId;
    final pid = (profileId != null && profileId > 0)
        ? profileId
        : _activeProfileId;
    return '$srv/$pid/$trackId';
  }

  String get _activePrefix => '$_safeServerId/$_activeProfileId/';

  String _normalizeTrackIdentityPart(Object? raw) {
    var value = (raw ?? '').toString().trim().toLowerCase();
    value = value.replaceFirst(RegExp(r'^\s*\d+\s*[-._)]\s*'), '');
    value = value.replaceAll(
      RegExp(
        r'\([^)]*(official|lyrics?|audio|video|visuali[sz]er|hd|4k|remaster)[^)]*\)',
        caseSensitive: false,
      ),
      ' ',
    );
    value = value.replaceAll(
      RegExp(
        r'\s*[-|–]\s*(official( audio| video)?|lyrics?|audio only|visuali[sz]er|hd|4k)\s*$',
        caseSensitive: false,
      ),
      ' ',
    );
    value = value.replaceAll(RegExp(r'[^a-z0-9]+'), ' ');
    return value.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  Set<String> _trackIdentityKeys(Map<String, dynamic> track) {
    final keys = <String>{};
    final fileHash = (track['file_hash'] ?? '').toString().trim().toLowerCase();
    if (fileHash.isNotEmpty) keys.add('hash:$fileHash');

    final title = _normalizeTrackIdentityPart(track['title']);
    final artist = _normalizeTrackIdentityPart(track['artist']);
    if (title.isNotEmpty && artist.isNotEmpty) {
      final album = _normalizeTrackIdentityPart(track['album']);
      keys.add('meta:$title|$artist|$album');
      final duration = (track['duration'] ?? track['duration_sec']) as num?;
      if (duration != null && duration > 0) {
        keys.add('duration:$title|$artist|${(duration / 5).round()}');
      }
    }
    return keys;
  }

  Future<void> _rememberPlaylistForOfflineEntry(
    String manifestKey,
    int playlistId,
  ) async {
    final entry = _manifest[manifestKey];
    if (entry == null) return;
    final playlists = List<int>.from((entry['playlist_ids'] as List?) ?? []);
    if (playlists.contains(playlistId)) return;
    playlists.add(playlistId);
    entry['playlist_ids'] = playlists;
    await _saveManifest();
  }

  Future<Directory> _baseDir() async {
    if (baseDirOverride != null) {
      if (!await baseDirOverride!.exists()) {
        await baseDirOverride!.create(recursive: true);
      }
      return baseDirOverride!;
    }
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/offline_music');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  Future<Directory> _profileDir() async {
    final base = await _baseDir();
    final dir = Directory('${base.path}/$_safeServerId/$_activeProfileId');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  Future<File> _manifestFile() async {
    final base = await _baseDir();
    return File('${base.path}/offline_music_index.json');
  }

  Future<void> init() async {
    if (kIsWeb) return;
    try {
      final mf = await _manifestFile();
      if (await mf.exists()) {
        final raw = jsonDecode(await mf.readAsString()) as Map<String, dynamic>;
        final loaded = raw.map(
          (k, v) => MapEntry(k, Map<String, dynamic>.from(v as Map)),
        );
        // Migrate legacy v1 flat trackId keys into active serverId/profileId scope
        final migrated = <String, Map<String, dynamic>>{};
        bool dirty = false;
        for (final entry in loaded.entries) {
          if (!entry.key.contains('/')) {
            final tid = int.tryParse(entry.key) ?? 0;
            if (tid > 0) {
              final ck = compositeKeyFor(tid);
              final val = Map<String, dynamic>.from(entry.value);
              val['server_id'] = _safeServerId;
              val['profile_id'] = _activeProfileId;
              val['track_id'] = tid;
              migrated[ck] = val;
              dirty = true;
            }
          } else {
            migrated[entry.key] = entry.value;
          }
        }
        _manifest = migrated;
        if (dirty) await _saveManifest();
      }
    } catch (_) {}
    notifyListeners();
  }

  Future<void> _saveManifest() async {
    if (kIsWeb) return;
    try {
      final mf = await _manifestFile();
      await mf.writeAsString(jsonEncode(_manifest));
    } catch (_) {}
  }

  int get totalBytesUsed => _manifest.entries
      .where((e) => e.key.startsWith(_activePrefix))
      .fold<int>(
        0,
        (sum, e) => sum + ((e.value['size_bytes'] as num?)?.toInt() ?? 0),
      );

  int get totalBytesAllProfiles => _manifest.values.fold<int>(
    0,
    (sum, e) => sum + ((e['size_bytes'] as num?)?.toInt() ?? 0),
  );

  List<Map<String, dynamic>> get offlineTracks =>
      _manifest.entries.where((e) => e.key.startsWith(_activePrefix)).map((e) {
        final tid =
            (e.value['track_id'] as num?)?.toInt() ??
            (int.tryParse(e.key.split('/').last) ?? 0);
        return {'id': tid, ...e.value};
      }).toList();

  bool isTrackOffline(int trackId) {
    final entry = _manifest[compositeKeyFor(trackId)];
    if (entry == null) return false;
    final p = entry['local_path'] as String?;
    return p != null && p.isNotEmpty && File(p).existsSync();
  }

  bool hasOfflineCopy(Map<String, dynamic> track) {
    final id = (track['id'] as num?)?.toInt() ?? 0;
    if (id > 0 && isTrackOffline(id)) return true;
    final identities = _trackIdentityKeys(track);
    if (identities.isEmpty) return false;
    for (final entry in _manifest.entries) {
      if (!entry.key.startsWith(_activePrefix)) continue;
      final path = (entry.value['local_path'] as String?) ?? '';
      if (path.isEmpty || !File(path).existsSync()) continue;
      if (_trackIdentityKeys(entry.value).intersection(identities).isNotEmpty) {
        return true;
      }
    }
    return false;
  }

  String? localAudioPath(
    int trackId, {
    String? expectedRelPath,
    String? expectedFileHash,
  }) {
    final entry = _manifest[compositeKeyFor(trackId)];
    if (entry == null) return null;
    if (expectedRelPath != null && expectedRelPath.isNotEmpty) {
      final storedRel = (entry['rel_path'] as String?) ?? '';
      if (storedRel.isNotEmpty && storedRel != expectedRelPath) {
        return null;
      }
    }
    if (expectedFileHash != null && expectedFileHash.isNotEmpty) {
      final storedHash = (entry['file_hash'] as String?) ?? '';
      if (storedHash.isNotEmpty && storedHash != expectedFileHash) {
        return null;
      }
    }
    final p = entry['local_path'] as String?;
    if (p != null && p.isNotEmpty && File(p).existsSync()) return p;
    return null;
  }

  String? localCoverPath(int trackId, {String? expectedRelPath}) {
    final entry = _manifest[compositeKeyFor(trackId)];
    if (entry == null) return null;
    if (expectedRelPath != null && expectedRelPath.isNotEmpty) {
      final storedRel = (entry['rel_path'] as String?) ?? '';
      if (storedRel.isNotEmpty && storedRel != expectedRelPath) {
        return null;
      }
    }
    final p = entry['cover_path'] as String?;
    if (p != null && p.isNotEmpty && File(p).existsSync()) return p;
    return null;
  }

  void cancelDownloads() {
    _cancelRequested = true;
    notifyListeners();
  }

  Future<void> downloadTrack(
    Map<String, dynamic> track, {
    int? playlistId,
  }) async {
    await downloadTracks([track], playlistId: playlistId);
  }

  Future<void> downloadTracks(List<dynamic> tracks, {int? playlistId}) async {
    if (kIsWeb) {
      lastError = 'Offline downloads are available in the mobile app.';
      notifyListeners();
      return;
    }
    if (downloading) {
      lastError =
          'A download is already in progress. Try again when it finishes.';
      notifyListeners();
      return;
    }
    downloading = true;
    _cancelRequested = false;
    downloadDone = 0;
    downloadTotal = tracks.length;
    failedCount = 0;
    lastError = null;
    notifyListeners();

    try {
      final profileDir = await _profileDir();
      final knownOfflineIdentity = <String, String>{};
      for (final entry in _manifest.entries) {
        if (!entry.key.startsWith(_activePrefix)) continue;
        final localPath = (entry.value['local_path'] as String?) ?? '';
        if (localPath.isEmpty || !await File(localPath).exists()) continue;
        for (final identity in _trackIdentityKeys(entry.value)) {
          knownOfflineIdentity.putIfAbsent(identity, () => entry.key);
        }
      }
      for (final raw in tracks) {
        if (_cancelRequested) break;
        final t = Map<String, dynamic>.from(raw as Map);
        final tid = (t['id'] as num?)?.toInt() ?? 0;
        if (tid <= 0) {
          failedCount++;
          lastError = 'This track is missing its library ID.';
          downloadDone++;
          notifyListeners();
          continue;
        }
        if (t['available'] == false) {
          failedCount++;
          lastError =
              '${t['title'] ?? 'Track'} is not available on the server.';
          downloadDone++;
          notifyListeners();
          continue;
        }
        currentTitle = (t['title'] as String?) ?? 'Track $tid';
        notifyListeners();

        final key = compositeKeyFor(tid);
        if (isTrackOffline(tid)) {
          if (playlistId != null) {
            await _rememberPlaylistForOfflineEntry(key, playlistId);
          }
          for (final identity in _trackIdentityKeys(t)) {
            knownOfflineIdentity.putIfAbsent(identity, () => key);
          }
          downloadDone++;
          notifyListeners();
          continue;
        }

        final identities = _trackIdentityKeys(t);
        String? matchingOfflineKey;
        for (final identity in identities) {
          matchingOfflineKey = knownOfflineIdentity[identity];
          if (matchingOfflineKey != null) break;
        }
        if (matchingOfflineKey != null) {
          if (playlistId != null) {
            await _rememberPlaylistForOfflineEntry(
              matchingOfflineKey,
              playlistId,
            );
          }
          for (final identity in identities) {
            knownOfflineIdentity.putIfAbsent(
              identity,
              () => matchingOfflineKey!,
            );
          }
          downloadDone++;
          notifyListeners();
          continue;
        }

        final drive = t['drive']?.toString() ?? '';
        final relPath = t['rel_path']?.toString() ?? '';
        if (drive.isEmpty || relPath.isEmpty) {
          failedCount++;
          lastError =
              'Track location is missing; refresh the music library and retry.';
          downloadDone++;
          notifyListeners();
          continue;
        }

        final ext = relPath.contains('.')
            ? '.${relPath.split('.').last}'
            : '.m4a';
        final finalAudio = File('${profileDir.path}/track_$tid$ext');
        final partAudio = File('${profileDir.path}/track_$tid$ext.part');
        IOSink? sink;

        try {
          final res = await api.getSignedStream(
            Uri.parse(api.streamUrl(drive, relPath)),
            headers: api.authHeaders,
          );
          if (res.statusCode >= 200 && res.statusCode < 300) {
            final expectedLen = res.contentLength;
            sink = partAudio.openWrite();
            await for (final chunk in res.stream) {
              if (_cancelRequested) break;
              await api.bandwidthLimiter?.acquireDownload(chunk.length);
              sink.add(chunk);
            }
            await sink.flush();
            await sink.close();
            sink = null;
            if (_cancelRequested) {
              if (await partAudio.exists()) await partAudio.delete();
              break;
            }
            final partSz = await partAudio.exists()
                ? await partAudio.length()
                : 0;
            if (partSz <= 0 ||
                (expectedLen != null &&
                    expectedLen > 0 &&
                    partSz != expectedLen)) {
              if (await partAudio.exists()) await partAudio.delete();
              failedCount++;
              lastError =
                  'The downloaded file was incomplete ($partSz bytes received). Try again.';
              downloadDone++;
              notifyListeners();
              continue;
            }
            await partAudio.rename(finalAudio.path);
          } else {
            final body = await res.stream.bytesToString();
            if (await partAudio.exists()) await partAudio.delete();
            throw HttpException(
              'Server returned ${res.statusCode}${body.isEmpty ? '' : ': $body'}',
            );
          }

          String coverPath = '';
          try {
            final covRes = await api.mediaHttpClient
                .get(
                  Uri.parse(api.musicCoverUrl(tid)),
                  headers: api.authHeaders,
                )
                .timeout(const Duration(seconds: 5));
            if (covRes.statusCode == 200 && covRes.bodyBytes.isNotEmpty) {
              final covFile = File('${profileDir.path}/cover_$tid.webp');
              await covFile.writeAsBytes(covRes.bodyBytes);
              coverPath = covFile.path;
            }
          } catch (_) {}

          final sz = await finalAudio.length();
          _manifest[key] = {
            'track_id': tid,
            'server_id': _safeServerId,
            'profile_id': _activeProfileId,
            'local_path': finalAudio.path,
            'cover_path': coverPath,
            'size_bytes': sz,
            'playlist_ids': playlistId != null ? [playlistId] : <int>[],
            'title': t['title'] ?? 'Track',
            'artist': t['artist'] ?? 'Unknown Artist',
            'album': t['album'] ?? '',
            'duration_sec': t['duration'] ?? 0,
            'drive': drive,
            'rel_path': relPath,
            'file_hash': t['file_hash'] ?? '',
            'downloaded_at': DateTime.now().toIso8601String(),
          };
          for (final identity in identities) {
            knownOfflineIdentity.putIfAbsent(identity, () => key);
          }
          await _saveManifest();
          await _enforceCap();
        } catch (e) {
          failedCount++;
          lastError = 'Could not download "$currentTitle": $e';
          try {
            await sink?.close();
          } catch (_) {}
          try {
            if (await partAudio.exists()) await partAudio.delete();
          } catch (_) {}
        }

        downloadDone++;
        notifyListeners();
      }
    } finally {
      downloading = false;
      currentTitle = '';
      notifyListeners();
    }
  }

  Future<void> removePlaylistOffline(int playlistId) async {
    final toRemove = <String>[];
    for (final entry in _manifest.entries) {
      if (!entry.key.startsWith(_activePrefix)) continue;
      final pls = List<int>.from((entry.value['playlist_ids'] as List?) ?? []);
      pls.remove(playlistId);
      entry.value['playlist_ids'] = pls;
      if (pls.isEmpty) {
        toRemove.add(entry.key);
      }
    }
    for (final k in toRemove) {
      await _deleteFilesForKey(k);
      _manifest.remove(k);
    }
    await _saveManifest();
    notifyListeners();
  }

  Future<void> removeTrackOffline(int trackId) async {
    final k = compositeKeyFor(trackId);
    await _deleteFilesForKey(k);
    _manifest.remove(k);
    await _saveManifest();
    notifyListeners();
  }

  Future<void> clearCurrentProfile() async {
    final keys = _manifest.keys
        .where((k) => k.startsWith(_activePrefix))
        .toList();
    for (final k in keys) {
      await _deleteFilesForKey(k);
      _manifest.remove(k);
    }
    await _saveManifest();
    notifyListeners();
  }

  /// Test helper: register an offline entry under explicit serverId/profileId.
  Future<void> debugRegisterEntryForTest({
    required String serverId,
    required int profileId,
    required int trackId,
    required String localPath,
    int sizeBytes = 1024,
    String title = 'Track',
  }) async {
    final k = compositeKeyFor(
      trackId,
      serverId: serverId,
      profileId: profileId,
    );
    _manifest[k] = {
      'track_id': trackId,
      'server_id': serverId,
      'profile_id': profileId,
      'local_path': localPath,
      'cover_path': '',
      'size_bytes': sizeBytes,
      'playlist_ids': <int>[],
      'title': title,
      'artist': 'Artist',
      'album': 'Album',
      'duration_sec': 120,
      'downloaded_at': DateTime.now().toIso8601String(),
    };
    await _saveManifest();
    notifyListeners();
  }

  Future<void> clearAll() async {
    for (final k in _manifest.keys.toList()) {
      await _deleteFilesForKey(k);
    }
    _manifest.clear();
    await _saveManifest();
    notifyListeners();
  }

  Future<void> _deleteFilesForKey(String k) async {
    final e = _manifest[k];
    if (e == null) return;
    for (final fKey in const ['local_path', 'cover_path']) {
      final p = e[fKey] as String?;
      if (p != null && p.isNotEmpty) {
        try {
          final f = File(p);
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
    }
  }

  Future<void> _enforceCap() async {
    const capBytes = _defaultCacheCapBytes;
    if (totalBytesUsed <= capBytes) return;
    final entries = _manifest.entries.toList()
      ..sort(
        (a, b) => (a.value['downloaded_at'] as String? ?? '').compareTo(
          b.value['downloaded_at'] as String? ?? '',
        ),
      );
    for (final e in entries) {
      if (totalBytesUsed <= capBytes) break;
      await _deleteFilesForKey(e.key);
      _manifest.remove(e.key);
    }
    await _saveManifest();
  }
}
