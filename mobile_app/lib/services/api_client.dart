import 'dart:convert';
import 'dart:io' show InternetAddressType, NetworkInterface, Socket;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

class UnauthorizedException implements Exception {
  final String message;
  UnauthorizedException([this.message = 'Unauthorized: invalid or missing API token']);
  @override
  String toString() => message;
}

class CloudApiClient {
  static const _prefKey = 'server_base_url';
  static const _tokenPrefKey = 'server_api_token';
  String baseUrl;
  String apiToken = '';
  bool? serverAuthRequired;

  CloudApiClient({String? baseUrl, String? apiToken})
      : baseUrl = baseUrl ?? (kIsWeb ? Uri.base.origin : 'http://192.168.1.100:8000'),
        apiToken = apiToken ?? '';

  Future<void> loadSavedUrl() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_prefKey);
    if (saved != null && saved.isNotEmpty) {
      baseUrl = saved.replaceAll(RegExp(r'/+$'), '');
    } else if (kIsWeb) {
      baseUrl = Uri.base.origin;
    }
    apiToken = (prefs.getString(_tokenPrefKey) ?? '').trim();
  }

  Future<void> saveUrl(String url) async {
    baseUrl = url.trim().replaceAll(RegExp(r'/+$'), '');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefKey, baseUrl);
  }

  Future<void> saveToken(String token) async {
    apiToken = token.trim();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_tokenPrefKey, apiToken);
  }

  Map<String, String> get authHeaders =>
      apiToken.isNotEmpty ? {'X-API-Key': apiToken} : const {};

  Map<String, String> _headers([Map<String, String>? extra]) => {
        if (apiToken.isNotEmpty) 'X-API-Key': apiToken,
        ...?extra,
      };

  void _checkAuth(int statusCode) {
    if (statusCode == 401) {
      throw UnauthorizedException();
    }
  }

  Future<http.Response> _get(Uri uri, {Duration? timeout}) async {
    final req = http.get(uri, headers: _headers());
    final res = timeout != null ? await req.timeout(timeout) : await req;
    _checkAuth(res.statusCode);
    return res;
  }

  Future<http.Response> _post(
    Uri uri, {
    Map<String, String>? headers,
    Object? body,
  }) async {
    final res = await http.post(uri, headers: _headers(headers), body: body);
    _checkAuth(res.statusCode);
    return res;
  }

  Future<http.Response> _delete(Uri uri) async {
    final res = await http.delete(uri, headers: _headers());
    _checkAuth(res.statusCode);
    return res;
  }

  Future<Map<String, dynamic>?> pingServer([String? candidate]) async {
    final target = (candidate ?? baseUrl).replaceAll(RegExp(r'/+$'), '');
    try {
      final res = await http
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

  Future<String?> autoDiscoverServer({void Function(String status)? onStatus}) async {
    if (kIsWeb) {
      final origin = Uri.base.origin;
      await saveUrl(origin);
      return origin;
    }

    onStatus?.call('Checking current server...');
    if (await _probeServer(baseUrl)) return baseUrl;

    final savedHost = Uri.tryParse(baseUrl)?.host ?? '';
    final preferredOctet = savedHost.split('.').length == 4 ? int.tryParse(savedHost.split('.').last) : null;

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
      if (preferredOctet != null && preferredOctet >= 1 && preferredOctet <= 254) {
        onStatus?.call('Probing $prefix.$preferredOctet...');
        final fast = 'http://$prefix.$preferredOctet:8000';
        if (await _probeServer(fast)) {
          await saveUrl(fast);
          return fast;
        }
      }

      onStatus?.call('Scanning $prefix.1–254...');
      final ips = List<String>.generate(254, (i) => '$prefix.${i + 1}');
      for (int i = 0; i < ips.length; i += 42) {
        final batch = ips.sublist(i, (i + 42).clamp(0, ips.length));
        final hits = await Future.wait(batch.map((ip) async {
          try {
            final sock = await Socket.connect(ip, 8000, timeout: const Duration(milliseconds: 500));
            sock.destroy();
            return ip;
          } catch (_) {
            return null;
          }
        }));
        for (final ip in hits.whereType<String>()) {
          final cand = 'http://$ip:8000';
          if (await _probeServer(cand)) {
            await saveUrl(cand);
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

  String _mediaUrl(String path, [Map<String, String>? query]) {
    final q = <String, String>{...?query};
    if (apiToken.isNotEmpty) q['token'] = apiToken;
    return _uri(path, q.isEmpty ? null : q).toString();
  }

  String photoThumbUrl(int id) => _mediaUrl('/api/photos/$id/thumb');
  String photoFullUrl(int id) => _mediaUrl('/api/photos/$id/full');
  String musicCoverUrl(int id) => _mediaUrl('/api/music/cover/$id');
  String streamUrl(String drive, String path) =>
      _mediaUrl('/api/stream', {'drive': drive, 'path': path});

  Future<List<dynamic>> getStorage() async {
    await pingServer();
    final res = await _get(_uri('/api/storage'), timeout: const Duration(seconds: 6));
    if (res.statusCode != 200) throw Exception('Storage error ${res.statusCode}');
    return (jsonDecode(res.body)['drives'] as List<dynamic>?) ?? [];
  }

  Future<Map<String, dynamic>> getPhotos(String drive, {int limit = 60, int offset = 0}) async {
    final res = await _get(_uri('/api/photos', {'drive': drive, 'limit': '$limit', 'offset': '$offset'}));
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

  Future<void> deletePhoto(int id) async {
    final res = await _delete(_uri('/api/photos/$id'));
    if (res.statusCode >= 300) throw Exception('Delete failed');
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

  Future<http.StreamedResponse> _sendWithProgress(
    http.MultipartRequest req,
    void Function(int sent, int total)? onProgress,
  ) async {
    req.headers.addAll(_headers());
    if (onProgress == null) {
      final res = await req.send();
      _checkAuth(res.statusCode);
      return res;
    }
    final total = req.contentLength;
    final stream = req.finalize();
    final streamedReq = http.StreamedRequest(req.method, req.url)
      ..headers.addAll(req.headers)
      ..contentLength = total;
    final respFuture = streamedReq.send();
    int sent = 0;
    await for (final chunk in stream) {
      sent += chunk.length;
      streamedReq.sink.add(chunk);
      onProgress(sent, total);
    }
    await streamedReq.sink.close();
    final res = await respFuture;
    _checkAuth(res.statusCode);
    return res;
  }

  Future<Map<String, dynamic>> uploadPhotos(
    String drive,
    List<PlatformFile> files, {
    void Function(int sent, int total)? onProgress,
  }) async {
    return uploadPhotoPaths(
      drive,
      files.map((f) => f.path).whereType<String>().toList(),
      onProgress: onProgress,
    );
  }

  Future<Map<String, dynamic>> uploadPhotoPaths(
    String drive,
    List<String> paths, {
    void Function(int sent, int total)? onProgress,
  }) async {
    final req = http.MultipartRequest('POST', _uri('/api/photos/upload'));
    req.fields['drive'] = drive;
    for (final p in paths) {
      req.files.add(await http.MultipartFile.fromPath('files', p));
    }
    final streamed = await _sendWithProgress(req, onProgress);
    final body = await streamed.stream.bytesToString();
    if (streamed.statusCode >= 300) throw Exception('Upload failed: ${streamed.statusCode}');
    return jsonDecode(body) as Map<String, dynamic>;
  }

  Future<List<dynamic>> getFiles(String drive, String path) async {
    final res = await _get(_uri('/api/files', {'drive': drive, 'path': path}));
    if (res.statusCode != 200) throw Exception('Files error');
    return (jsonDecode(res.body)['items'] as List<dynamic>?) ?? [];
  }

  Future<void> mkdir(String drive, String path, String name) async {
    final res = await _post(
      _uri('/api/mkdir'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'drive': drive, 'path': path, 'name': name}),
    );
    if (res.statusCode >= 300) throw Exception(jsonDecode(res.body)['detail'] ?? 'Failed');
  }

  Future<void> uploadFiles(
    String drive,
    String path,
    List<PlatformFile> files, {
    void Function(int sent, int total)? onProgress,
  }) async {
    await uploadFilePaths(
      drive,
      path,
      files.map((f) => f.path).whereType<String>().toList(),
      onProgress: onProgress,
    );
  }

  Future<void> uploadFilePaths(
    String drive,
    String path,
    List<String> paths, {
    void Function(int sent, int total)? onProgress,
  }) async {
    final req = http.MultipartRequest('POST', _uri('/api/upload'));
    req.fields['drive'] = drive;
    req.fields['path'] = path;
    for (final p in paths) {
      req.files.add(await http.MultipartFile.fromPath('files', p));
    }
    final streamed = await _sendWithProgress(req, onProgress);
    if (streamed.statusCode >= 300) throw Exception('Upload failed');
  }

  Future<void> renameItem(String drive, String path, String newName) async {
    final res = await _post(
      _uri('/api/rename'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'drive': drive, 'path': path, 'new_name': newName}),
    );
    if (res.statusCode >= 300) throw Exception(jsonDecode(res.body)['detail'] ?? 'Rename failed');
  }

  Future<void> moveItem(String srcDrive, String srcPath, String dstDrive, String dstPath) async {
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
    if (res.statusCode >= 300) throw Exception(jsonDecode(res.body)['detail'] ?? 'Move failed');
  }

  Future<void> deleteItem(String drive, String path) async {
    final res = await _delete(_uri('/api/files', {'drive': drive, 'path': path}));
    if (res.statusCode >= 300) throw Exception('Delete failed');
  }

  Future<Map<String, dynamic>> getProperties(String drive, String path) async {
    final res = await _get(_uri('/api/properties', {'drive': drive, 'path': path}));
    if (res.statusCode != 200) throw Exception('Properties error');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getMusicHome(String range) async {
    final res = await _get(_uri('/api/music/home', {'range': range}));
    if (res.statusCode != 200) throw Exception('Music home error');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getMusicLibrary([String q = '', int limit = 60, int offset = 0]) async {
    final res = await _get(_uri('/api/music/library', {'q': q, 'limit': '$limit', 'offset': '$offset'}));
    if (res.statusCode != 200) throw Exception('Library error');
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

  Future<Map<String, dynamic>> getTrackStats(int trackId) async {
    final res = await _get(_uri('/api/music/stats/$trackId'));
    if (res.statusCode != 200) return {'plays': 0, 'seconds_listened': 0};
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> sendHeartbeat(int trackId, int secondsDelta, bool completed) async {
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
    final res = await _delete(_uri('/api/playlists/$playlistId/tracks/$trackId'));
    if (res.statusCode >= 300) throw Exception('Remove track error');
  }

  // ============================================================================
  // VIDEO STREAMING ENDPOINTS
  // ============================================================================
  String videoThumbnailUrl(int id) => _mediaUrl('/api/videos/$id/thumbnail');
  String videoSubtitleUrl(int id) => _mediaUrl('/api/videos/$id/subtitle');
  String videoStreamUrl(int id, {bool transcode = false}) =>
      _mediaUrl('/api/videos/$id/stream', transcode ? {'transcode': '1'} : null);

  Future<Map<String, dynamic>> getVideos({
    String category = '',
    String q = '',
    int limit = 60,
    int offset = 0,
  }) async {
    final res = await _get(_uri('/api/videos', {
      'category': category,
      'q': q,
      'limit': '$limit',
      'offset': '$offset',
    }));
    if (res.statusCode != 200) throw Exception('Videos error');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getVideoDetail(int id) async {
    final res = await _get(_uri('/api/videos/$id'));
    if (res.statusCode != 200) throw Exception('Video detail error');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> scanVideos() async {
    await _post(_uri('/api/videos/scan'));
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
          if (durationSeconds != null && durationSeconds > 0) 'duration_seconds': durationSeconds,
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

  Future<void> cancelDownloadJob(String jobId) async {
    await _post(_uri('/api/downloader/cancel/$jobId'));
  }

  Future<List<dynamic>> getRecent({int days = 30}) async {
    final res = await _get(_uri('/api/recent', {'days': '$days'}));
    if (res.statusCode != 200) return [];
    return (jsonDecode(res.body)['items'] as List<dynamic>?) ?? [];
  }

  // ============================================================================
  // BOOKS & AUDIBLEZ AUDIOBOOK ENDPOINTS
  // ============================================================================
  String bookCoverUrl(int id) => _mediaUrl('/api/books/$id/cover');
  String bookStreamUrl(int id, {int? chapterIndex}) => _mediaUrl(
        '/api/books/$id/stream',
        chapterIndex != null ? {'chapter_index': '$chapterIndex'} : null,
      );

  Future<Map<String, dynamic>> getBooksStatus() async {
    final res = await _get(_uri('/api/books/status'));
    if (res.statusCode != 200) throw Exception('Books status error');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getBooks({String q = '', String? drive, String? status, int limit = 60, int offset = 0}) async {
    final params = <String, String>{'limit': '$limit', 'offset': '$offset'};
    if (q.isNotEmpty) params['q'] = q;
    if (drive != null && drive.isNotEmpty) params['drive'] = drive;
    if (status != null && status.isNotEmpty) params['status'] = status;
    final res = await _get(_uri('/api/books', params));
    if (res.statusCode != 200) throw Exception('Books error');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> uploadBookPaths(
    String drive,
    List<String> paths, {
    void Function(int sent, int total)? onProgress,
  }) async {
    final req = http.MultipartRequest('POST', _uri('/api/books/upload'));
    req.fields['drive'] = drive;
    for (final p in paths) {
      req.files.add(await http.MultipartFile.fromPath('files', p));
    }
    final streamed = await _sendWithProgress(req, onProgress);
    final body = await streamed.stream.bytesToString();
    if (streamed.statusCode >= 300) throw Exception('Book upload failed: ${streamed.statusCode}');
    return jsonDecode(body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> uploadBookFiles(
    String drive,
    List<PlatformFile> files, {
    void Function(int sent, int total)? onProgress,
  }) async {
    final req = http.MultipartRequest('POST', _uri('/api/books/upload'));
    req.fields['drive'] = drive;
    for (final f in files) {
      if (f.path != null && f.path!.isNotEmpty) {
        req.files.add(await http.MultipartFile.fromPath('files', f.path!));
      } else {
        final bytes = await f.readAsBytes();
        req.files.add(http.MultipartFile.fromBytes('files', bytes, filename: f.name));
      }
    }
    final streamed = await _sendWithProgress(req, onProgress);
    final body = await streamed.stream.bytesToString();
    if (streamed.statusCode >= 300) throw Exception('Book upload failed: ${streamed.statusCode}');
    return jsonDecode(body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> importBookFromHdd(String drive, String path) async {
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

  Future<String> convertBook(int id, String voice, double speed) async {
    final res = await _post(
      _uri('/api/books/$id/convert'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'voice': voice, 'speed': speed}),
    );
    if (res.statusCode >= 300) throw Exception('Convert failed');
    return jsonDecode(res.body)['job_id'] as String;
  }

  Future<List<dynamic>> getBookJobs() async {
    final res = await _get(_uri('/api/books/jobs'));
    if (res.statusCode != 200) return [];
    return (jsonDecode(res.body)['jobs'] as List<dynamic>?) ?? [];
  }

  Future<void> cancelBookJob(String jobId) async {
    await _post(_uri('/api/books/jobs/$jobId/cancel'));
  }

  Future<void> saveBookProgress(int id, double posSeconds, int chapterIndex, [double? speed]) async {
    try {
      await _post(
        _uri('/api/books/$id/progress'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'resume_position_seconds': posSeconds,
          'resume_chapter_index': chapterIndex,
          'playback_speed': ?speed,
        }),
      );
    } catch (_) {}
  }

  Future<void> deleteBook(int id) async {
    final res = await _delete(_uri('/api/books/$id'));
    if (res.statusCode >= 300) throw Exception('Delete book failed');
  }

  // ==================== DOCUMENTS VAULT (OBSIDIAN-STYLE) ====================
  Future<Map<String, dynamic>> getDocsTree(String drive) async {
    final res = await _get(_uri('/api/docs/tree', {'drive': drive}));
    if (res.statusCode != 200) throw Exception('Docs tree error ${res.statusCode}');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> createDocFolder(String drive, String path, String name) async {
    final res = await _post(
      _uri('/api/docs/mkdir'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'drive': drive, 'path': path, 'name': name}),
    );
    if (res.statusCode >= 300) throw Exception('Create folder failed');
  }

  Future<Map<String, dynamic>> createDocFile(
    String drive,
    String path,
    String filename, [
    String content = '',
  ]) async {
    final res = await _post(
      _uri('/api/docs/create'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'drive': drive,
        'path': path,
        'filename': filename,
        'content': content,
      }),
    );
    if (res.statusCode >= 300) throw Exception('Create doc failed');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getDocContent(String drive, String path) async {
    final res = await _get(_uri('/api/docs/content', {'drive': drive, 'path': path}));
    if (res.statusCode != 200) throw Exception('Doc load error ${res.statusCode}');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  String docPdfPageUrl(String drive, String path, int page) =>
      _mediaUrl('/api/docs/pdf_page', {'drive': drive, 'path': path, 'page': '$page'});

  String docRawUrl(String drive, String path) =>
      _mediaUrl('/api/docs/raw', {'drive': drive, 'path': path});

  Future<void> saveDocContent(String drive, String path, String content) async {
    final res = await _post(
      _uri('/api/docs/save'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'drive': drive, 'path': path, 'content': content}),
    );
    if (res.statusCode >= 300) throw Exception('Save failed');
  }

  Future<void> uploadDocFiles(
    String drive,
    String path,
    List<PlatformFile> files, {
    void Function(int sent, int total)? onProgress,
  }) async {
    final req = http.MultipartRequest('POST', _uri('/api/docs/upload'));
    req.fields['drive'] = drive;
    req.fields['path'] = path;
    for (final f in files) {
      if (f.path != null && f.path!.isNotEmpty) {
        req.files.add(await http.MultipartFile.fromPath('files', f.path!));
      } else {
        final bytes = await f.readAsBytes();
        req.files.add(http.MultipartFile.fromBytes('files', bytes, filename: f.name));
      }
    }
    final streamed = await _sendWithProgress(req, onProgress);
    if (streamed.statusCode >= 300) throw Exception('Doc upload failed: ${streamed.statusCode}');
  }

  Future<void> renameDocItem(String drive, String path, String newName) async {
    final res = await _post(
      _uri('/api/docs/rename'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'drive': drive, 'path': path, 'new_name': newName}),
    );
    if (res.statusCode >= 300) throw Exception('Rename failed');
  }

  Future<void> moveDocItem(String drive, String srcPath, String dstFolder) async {
    final res = await _post(
      _uri('/api/docs/move'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'drive': drive, 'src_path': srcPath, 'dst_folder': dstFolder}),
    );
    if (res.statusCode >= 300) throw Exception('Move failed');
  }

  Future<void> deleteDocItem(String drive, String path) async {
    final res = await _delete(_uri('/api/docs/item', {'drive': drive, 'path': path}));
    if (res.statusCode >= 300) throw Exception('Delete failed');
  }
}
