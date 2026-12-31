import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:audio_service/audio_service.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';

import 'core/app_theme.dart';
import 'screens/downloader_screen.dart';
import 'screens/files_screen.dart';
import 'screens/home_screen.dart';
import 'screens/music_screen.dart';
import 'screens/photos_screen.dart';
import 'screens/search_screen.dart';
import 'screens/settings_screen.dart';
import 'screens/transfers_screen.dart';
import 'screens/videos_screen.dart';
import 'services/api_client.dart';
import 'services/app_lock_service.dart';
import 'services/audio_controller.dart';
import 'services/notification_service.dart';
import 'services/offline_music_service.dart';
import 'services/transfer_queue.dart';
import 'widgets/app_lock_gate.dart';
import 'widgets/dialogs.dart';
import 'widgets/mini_player.dart';
import 'widgets/qr_scanner_screen.dart';

NodeCloudAudioHandler? globalAudioHandler;

// Legacy camera-backup jobs can survive an app upgrade. This dispatcher is a
// no-op while startup cancels the old uniquely named job.
@pragma('vm:entry-point')
void _legacyBackupCleanupDispatcher() {
  Workmanager().executeTask((task, inputData) async => true);
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
    try {
      final prefs = await SharedPreferences.getInstance();
      for (final key in [
        'cam_backup_enabled',
        'cam_backup_drive',
        'cam_backup_albums',
        'cam_backup_interval_min',
        'cam_backup_charging_only',
        'cam_backup_last_at',
      ]) {
        await prefs.remove(key);
      }
      final appSupport = await getApplicationSupportDirectory();
      final oldLedger = File(
        '${appSupport.path}${Platform.pathSeparator}nodecloud_camera_ledger.json',
      );
      if (await oldLedger.exists()) await oldLedger.delete();
      final workmanager = Workmanager();
      await workmanager.initialize(_legacyBackupCleanupDispatcher);
      await workmanager.cancelByUniqueName('nodecloud_camera_backup');
    } catch (_) {}
  }
  globalAudioHandler = await AudioService.init(
    builder: () => NodeCloudAudioHandler(),
    config: const AudioServiceConfig(
      androidNotificationChannelId:
          'com.localcloud.local_cloud_app.channel.audio',
      androidNotificationChannelName: 'Music Playback',
      androidNotificationOngoing: true,
      androidStopForegroundOnPause: true,
    ),
  );
  runApp(const NodeCloudApp());
}

class NodeCloudApp extends StatefulWidget {
  const NodeCloudApp({super.key});

  @override
  State<NodeCloudApp> createState() => _NodeCloudAppState();
}

class _NodeCloudAppState extends State<NodeCloudApp> {
  bool _darkMode = true;
  String _bgStyle = 'obsidian'; // obsidian | black | slate | midnight
  final AppLockService _appLock = AppLockService();

  @override
  void initState() {
    super.initState();
    _loadAppearance();
    _appLock.load();
  }

  Future<void> _loadAppearance() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _darkMode = prefs.getBool('dark_mode') ?? true;
      _bgStyle = prefs.getString('bg_style') ?? 'obsidian';
    });
  }

  Future<void> _toggleTheme() async {
    final next = !_darkMode;
    setState(() => _darkMode = next);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('dark_mode', next);
  }

  Future<void> _setBgStyle(String style) async {
    setState(() => _bgStyle = style);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('bg_style', style);
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Node Cloud',
      debugShowCheckedModeBanner: false,
      themeMode: _darkMode ? ThemeMode.dark : ThemeMode.light,
      darkTheme: AppColors.buildDarkTheme(_bgStyle),
      theme: AppColors.buildLightTheme(),
      home: AppLockGate(
        lockService: _appLock,
        child: CloudShell(
          isDark: _darkMode,
          bgStyle: _bgStyle,
          onToggleTheme: _toggleTheme,
          onChangeBg: _setBgStyle,
          appLock: _appLock,
        ),
      ),
    );
  }
}

class CloudShell extends StatefulWidget {
  final bool isDark;
  final String bgStyle;
  final VoidCallback onToggleTheme;
  final ValueChanged<String> onChangeBg;
  final AppLockService? appLock;

  const CloudShell({
    super.key,
    required this.isDark,
    required this.bgStyle,
    required this.onToggleTheme,
    required this.onChangeBg,
    this.appLock,
  });

  @override
  State<CloudShell> createState() => _CloudShellState();
}

class _CloudShellState extends State<CloudShell> with WidgetsBindingObserver {
  final CloudApiClient _api = CloudApiClient();
  late final AudioController _audio;
  late final OfflineMusicService _offlineMusic;
  late final TransferQueueService _transfers;
  StreamSubscription<String>? _skippedSub;

  int _tabIndex = 0; // 0: Home, 1: Photos, 2: Media, 3: Files, 4: Music, 5: Apps, 6: Settings
  bool _cardsExpanded = false;
  int _carouselIndex = 0;

  List<dynamic> _drives = [];
  String? _currentDrive;
  bool _loading = true;
  bool _authError = false;
  bool _signatureError = false;
  String? _error;
  bool _discoveringIp = false;
  bool _authDialogVisible = false;
  StreamSubscription<String>? _authSub;

  // Photos & Upload Queue
  int _photoTotal = 0;
  List<dynamic> _photoGroups = [];
  List<dynamic> _photoItems = [];
  int? _initialPhotoId;
  bool _loadingMorePhotos = false;
  final ScrollController _photosScrollCtrl = ScrollController();
  bool _selectingPhotos = false;
  final Set<int> _selectedPhotoIds = {};
  bool _syncing = false;
  bool _appLoading = false;
  int _syncCurrent = 0;
  int _syncTotal = 0;
  int _syncBytesDone = 0;
  int _syncBytesTotal = 0;
  String _syncLabel = '';
  final List<Map<String, dynamic>> _uploadQueue = [];
  bool _queueRunning = false;
  bool _cancelRequested = false;

  // Files
  String _currentPath = '';
  List<dynamic> _files = [];
  int _filesPage = 1;
  bool _hasMoreFiles = false;
  bool _loadingMoreFiles = false;
  Map<String, String>? _clipboard;
  bool _selectingFiles = false;
  final Set<String> _selectedFilePaths = {};
  DateTime? _lastBackPress;

  // Music, Dashboard & Health
  Map<String, dynamic> _musicHome = {};
  List<dynamic> _musicLibrary = [];
  List<dynamic> _playlists = [];
  Map<String, dynamic> _dashboard = {};
  Map<String, dynamic> _storageHealth = {};
  List<dynamic> _activeDownloadJobs = [];
  Timer? _downloadPollTimer;

  String _lastObservedBaseUrl = '';
  bool _endpointRefreshQueued = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _offlineMusic = OfflineMusicService(api: _api);
    _audio = AudioController(
      _api,
      audioHandler: globalAudioHandler,
      offlineMusic: _offlineMusic,
    );
    _audio.addListener(_onAudioChanged);
    _api.endpointManager.addListener(_onEndpointChanged);
    _skippedSub = _audio.skippedNoticeStream.listen((msg) {
      if (mounted) _showSnack(msg);
    });
    _transfers = TransferQueueService(
      api: _api,
      onTaskCompleted: (task) async {
        if (task.kind == 'photo') {
          await _loadPhotos();
        } else {
          if (task.isVideo) await _api.scanVideos();
          await Future.wait([_loadFiles(), _loadPhotos()]);
        }
        unawaited(_refreshAll());
      },
      onConflictPrompt: (task) => _askConflictAction(
        FileConflictException(
          path: task.conflictPath ?? task.filename,
          existingSize: task.conflictExistingSize,
        ),
      ),
    );
    _photosScrollCtrl.addListener(() {
      if (_photosScrollCtrl.position.pixels >=
          _photosScrollCtrl.position.maxScrollExtent - 350) {
        _loadMorePhotos();
      }
    });
    _init();
  }

  void _onAudioChanged() {
    if (!mounted) return;
    final notice = _audio.fallbackNotice;
    if (notice != null) {
      _audio.fallbackNotice = null;
      _showSnack(notice);
    }
    setState(() {});
  }

  void _onEndpointChanged() {
    if (!mounted) return;
    final nextBase = _api.baseUrl;
    final baseChanged = nextBase != _lastObservedBaseUrl;
    _lastObservedBaseUrl = nextBase;
    if (baseChanged && _error != null && !_authError && !_signatureError) {
      _error = 'Offline or unreachable: $nextBase';
    }
    setState(() {});
    if ((baseChanged || _error != null) &&
        _api.endpointManager.isOnlineRoute &&
        !_loading &&
        !_endpointRefreshQueued) {
      _endpointRefreshQueued = true;
      unawaited(
        _refreshAll().whenComplete(() {
          _endpointRefreshQueued = false;
        }),
      );
    }
  }

  Future<void> _init() async {
    if (!kIsWeb && Platform.isAndroid) {
      if (await Permission.notification.isDenied) {
        await Permission.notification.request();
      }
    }
    await _api.loadSavedUrl();
    await _api.endpointManager.refreshRoute();
    _authSub = _api.authRequiredStream.listen((reason) {
      _transfers.pauseAllForAuth();
      if (mounted && !_authDialogVisible) {
        _authDialogVisible = true;
        final String msg;
        if (reason == 'expired_token' || reason == 'token_expired') {
          msg =
              'Device token expired. Scan the Admin QR to refresh this device.';
        } else if (reason == 'revoked_device' || reason == 'device_revoked') {
          msg = 'Device token was revoked. Scan the Admin QR to pair this device again.';
        } else {
          msg = 'The saved device token was rejected. Scan the Admin QR to refresh this device.';
        }
        Future.microtask(() async {
          try {
            // An upload can receive a stale auth failure while the stored
            // device token is still valid (for example during a route switch).
            // Recheck the saved credential once before interrupting the user.
            if (_api.apiToken.isNotEmpty) {
              _api.resetAuthSuspension();
              try {
                await _api.getStorage();
                if (!mounted) return;
                await _refreshAll();
                if (!_api.isAuthSuspended && !_authError) {
                  _showSnack('Connection restored; queued uploads resumed');
                  return;
                }
              } catch (_) {
                // Keep the persisted transfer queue paused until the device is
                // paired again; do not discard or restart the upload files.
              }
            }
            if (mounted) await _openServerDialog(promptReason: msg);
          } finally {
            _authDialogVisible = false;
          }
        });
      }
    });
    await _offlineMusic.init();
    unawaited(_audio.restorePersistedState());
    unawaited(_api.enforceThumbnailCacheLimit());
    await _refreshAll();
    unawaited(_transfers.init());
    _downloadPollTimer = Timer.periodic(
      const Duration(seconds: 4),
      (_) => _loadActiveDownloads(),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(_audio.persistState());
    } else if (state == AppLifecycleState.resumed) {
      unawaited(_api.endpointManager.refreshRouteOnResume());
      _transfers.onAppResume();
    }
  }

  Future<void> _loadActiveDownloads() async {
    if (_authError || _drives.isEmpty) return;
    try {
      final jobs = await _api.getDownloadJobs();
      final active = jobs
          .where((j) => j['status'] == 'running' || j['status'] == 'queued')
          .toList();
      if (mounted && (active.isNotEmpty || _activeDownloadJobs.isNotEmpty)) {
        setState(() => _activeDownloadJobs = active);
      }
    } catch (_) {}
  }

  Future<void> _refreshAll() async {
    setState(() {
      _loading = true;
      _error = null;
      _authError = false;
      _signatureError = false;
    });
    try {
      final drives = await _api.getStorage();
      _drives = drives;
      try {
        await _api.fetchAuthMe();
      } catch (_) {}
      if (_currentDrive == null && drives.isNotEmpty) {
        final avail = drives.firstWhere(
          (d) => d['available'] == true,
          orElse: () => drives.first,
        );
        _currentDrive = avail['drive'] as String?;
      }
      if (!_api.isUploadOnly) {
        try {
          _dashboard = await _api.getDashboard();
        } catch (_) {}
        try {
          _storageHealth = await _api.getStorageHealth();
        } catch (_) {}
        unawaited(_loadActiveDownloads());
      } else {
        _dashboard = {};
        _storageHealth = {};
      }
      _transfers.resumePausedByAuth();
    } on ServerIdentityMismatchException catch (e) {
      _authError = true;
      _error = e.toString();
      if (mounted) {
        Future.microtask(() => _showServerIdentityMismatchDialog(e));
      }
    } on UnauthorizedException catch (e) {
      _authError = true;
      _error = e.message;
    } on RequestSignatureException catch (e) {
      _signatureError = true;
      _error = e.toString();
    } catch (e) {
      _error = e.toString();
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _openApp(int tabIndex, Future<void> Function()? loader) async {
    setState(() {
      _cardsExpanded = false;
      _tabIndex = tabIndex;
      _appLoading = loader != null;
    });
    if (loader != null) {
      try {
        await loader();
      } on UnauthorizedException {
        if (mounted) {
          _showSnack('API token required or invalid');
          unawaited(
            _openServerDialog(promptReason: 'Enter a valid Server API Token'),
          );
        }
      } catch (e) {
        if (mounted) _showSnack('Load error: $e');
      } finally {
        if (mounted) setState(() => _appLoading = false);
      }
    }
  }

  Future<void> _loadPhotos() async {
    if (_currentDrive == null) return;
    final data = await _api.getPhotos(_currentDrive!, limit: 60, offset: 0);
    if (!mounted) return;
    setState(() {
      _photoTotal = (data['total'] as int?) ?? 0;
      _photoGroups = (data['groups'] as List<dynamic>?) ?? [];
      _photoItems = (data['items'] as List<dynamic>?) ?? [];
    });
  }

  Future<void> _loadMorePhotos() async {
    if (_loadingMorePhotos ||
        _currentDrive == null ||
        _photoItems.length >= _photoTotal) {
      return;
    }
    _loadingMorePhotos = true;
    try {
      final data = await _api.getPhotos(
        _currentDrive!,
        limit: 60,
        offset: _photoItems.length,
      );
      final moreItems = (data['items'] as List<dynamic>?) ?? [];
      final moreGroups = (data['groups'] as List<dynamic>?) ?? [];
      if (mounted && moreItems.isNotEmpty) {
        setState(() {
          _photoItems.addAll(moreItems);
          for (final mg in moreGroups) {
            final gMap = mg as Map<String, dynamic>;
            final existingIdx = _photoGroups.indexWhere(
              (eg) => eg['date'] == gMap['date'],
            );
            if (existingIdx >= 0) {
              (_photoGroups[existingIdx]['items'] as List<dynamic>).addAll(
                gMap['items'] as List<dynamic>,
              );
            } else {
              _photoGroups.add(gMap);
            }
          }
        });
      }
    } finally {
      _loadingMorePhotos = false;
    }
  }

  Future<void> _loadFiles() async {
    if (_currentDrive == null) return;
    final res = await _api.getFilesPage(
      _currentDrive!,
      _currentPath,
      page: 1,
      limit: 100,
    );
    if (!mounted) return;
    setState(() {
      _files = (res['items'] as List<dynamic>?) ?? [];
      _filesPage = 1;
      _hasMoreFiles = res['has_more'] == true;
    });
  }

  Future<void> _loadMoreFiles() async {
    if (_currentDrive == null || _loadingMoreFiles || !_hasMoreFiles) return;
    setState(() => _loadingMoreFiles = true);
    try {
      final nextPage = _filesPage + 1;
      final res = await _api.getFilesPage(
        _currentDrive!,
        _currentPath,
        page: nextPage,
        limit: 100,
      );
      if (!mounted) return;
      final more = (res['items'] as List<dynamic>?) ?? [];
      setState(() {
        _files = [..._files, ...more];
        _filesPage = nextPage;
        _hasMoreFiles = res['has_more'] == true;
      });
    } finally {
      if (mounted) setState(() => _loadingMoreFiles = false);
    }
  }

  Future<void> _loadMusicHome(String range) async {
    try {
      final data = await _api.getMusicHome(range);
      if (mounted) setState(() => _musicHome = data);
    } catch (_) {}
  }

  Future<void> _loadMusicLibrary(String query) async {
    try {
      final data = await _api.getMusicLibrary(query);
      if (mounted) {
        setState(
          () => _musicLibrary = (data['tracks'] as List<dynamic>?) ?? [],
        );
      }
    } catch (_) {}
  }

  Future<void> _loadPlaylists() async {
    final pls = await _api.getPlaylists();
    if (mounted) setState(() => _playlists = pls);
  }

  Future<void> _pickAndSyncPhotos() async {
    if (_currentDrive == null) return;
    final files = await FilePicker.pickFiles(type: FileType.media);
    if (files.isEmpty) return;
    final paths = files.map((f) => f.path).toList();
    if (paths.every((p) => p != null && p.isNotEmpty)) {
      _runBackgroundPhotoUpload(paths.cast<String>());
    } else {
      _runBackgroundFileUpload('Photos', files);
    }
  }

  Future<void> _pickAndUploadFiles() async {
    if (_currentDrive == null) return;
    final files = await FilePicker.pickFiles();
    if (files.isEmpty) return;
    _runBackgroundFileUpload(_currentPath, files);
  }

  Future<void> _runBackgroundFileUpload(
    String destFolder,
    List<PlatformFile> files, {
    bool isVideo = false,
  }) async {
    if (_currentDrive == null || files.isEmpty) return;
    final nullablePaths = files.map((f) => f.path).toList();
    if (nullablePaths.every((p) => p != null && p.isNotEmpty)) {
      final paths = nullablePaths.cast<String>();
      _transfers.enqueuePaths(
        drive: _currentDrive!,
        relDir: destFolder,
        paths: paths,
        kind: 'file',
        isVideo: isVideo,
        conflictMode: 'rename',
      );
      _showSnack('Queued ${paths.length} upload(s)');
      return;
    }
    int addedBytes = 0;
    for (final f in files) {
      final fileBytes = await f.length() ?? 0;
      addedBytes += fileBytes;
      _uploadQueue.add({
        'kind': 'file',
        'drive': _currentDrive!,
        'folder': destFolder,
        'file': f,
        'name': f.name,
        'bytes': fileBytes,
        'isVideo': isVideo,
        'conflictMode': 'rename',
      });
    }
    setState(() {
      _syncing = true;
      _syncTotal += files.length;
      _syncBytesTotal += addedBytes;
    });
    _processUploadQueue();
  }

  Future<void> _runBackgroundPhotoUpload(List<String> paths) async {
    if (_currentDrive == null || paths.isEmpty) return;
    _transfers.enqueuePaths(
      drive: _currentDrive!,
      relDir: 'Photos',
      paths: paths,
      kind: 'photo',
      conflictMode: 'rename',
    );
    _showSnack('Queued ${paths.length} photo/video upload(s)');
  }

  void _cancelUploadQueue() {
    _cancelRequested = true;
    _uploadQueue.clear();
    setState(() {
      _syncing = false;
      _syncCurrent = 0;
      _syncTotal = 0;
      _syncBytesDone = 0;
      _syncBytesTotal = 0;
      _syncLabel = '';
    });
    _showSnack('Upload cancelled');
  }

  Future<String?> _askConflictAction(FileConflictException e) async {
    if (!mounted) return null;
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('File Already Exists'),
        content: Text(
          '"${e.path}" already exists (${AppFormatters.fmtBytes(e.existingSize)}).\nWhat would you like to do?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'cancel'),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'skip'),
            child: const Text('Skip'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'rename'),
            child: const Text('Keep Both (Rename)'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, 'overwrite'),
            child: const Text('Overwrite'),
          ),
        ],
      ),
    );
  }

  Future<void> _runTaskUpload(
    Map<String, dynamic> task,
    int itemBytes,
    int completedBytes, {
    bool overwrite = false,
    String conflictMode = 'fail',
  }) async {
    if (task['kind'] == 'photo') {
      final out = await _api.uploadPhotoPaths(
        task['drive'] as String,
        [task['path'] as String],
        overwrite: overwrite,
        conflictMode: conflictMode,
        onProgress: (sent, total) {
          if (!mounted) return;
          final scaled = total > 0 && itemBytes > 0
              ? (sent * itemBytes / total).round()
              : sent;
          final done = completedBytes + scaled;
          setState(
            () => _syncBytesDone = _syncBytesTotal > 0
                ? done.clamp(0, _syncBytesTotal)
                : done,
          );
        },
      );
      await _loadPhotos();
      task['_uploaded'] = (out['uploaded_count'] as int?) ?? 0;
      task['_skipped'] = (out['skipped_count'] as int?) ?? 0;
    } else {
      await _api.uploadFiles(
        task['drive'] as String,
        task['folder'] as String,
        [task['file'] as PlatformFile],
        overwrite: overwrite,
        conflictMode: conflictMode,
        onProgress: (sent, total) {
          if (!mounted) return;
          final scaled = total > 0 && itemBytes > 0
              ? (sent * itemBytes / total).round()
              : sent;
          final done = completedBytes + scaled;
          setState(
            () => _syncBytesDone = _syncBytesTotal > 0
                ? done.clamp(0, _syncBytesTotal)
                : done,
          );
        },
      );
      if (task['isVideo'] == true) await _api.scanVideos();
      await Future.wait([_loadFiles(), _loadPhotos()]);
      task['_uploaded'] = 1;
      task['_skipped'] = 0;
    }
  }

  Future<void> _processUploadQueue() async {
    if (_queueRunning) return;
    _queueRunning = true;
    _cancelRequested = false;
    int uploaded = 0, skipped = 0;
    int completedBytes = 0;
    while (_uploadQueue.isNotEmpty && mounted && !_cancelRequested) {
      final task = _uploadQueue.removeAt(0);
      final itemBytes = (task['bytes'] as int?) ?? 0;
      setState(() {
        _syncCurrent++;
        _syncLabel = task['name'] as String;
      });
      try {
        await _runTaskUpload(
          task,
          itemBytes,
          completedBytes,
          conflictMode: (task['conflictMode'] as String?) ?? 'fail',
        );
        uploaded += (task['_uploaded'] as int?) ?? 0;
        skipped += (task['_skipped'] as int?) ?? 0;
      } on FileConflictException catch (ce) {
        final action = await _askConflictAction(ce);
        if (action == 'overwrite' || action == 'rename') {
          try {
            await _runTaskUpload(
              task,
              itemBytes,
              completedBytes,
              overwrite: action == 'overwrite',
              conflictMode: action == 'rename' ? 'rename' : 'fail',
            );
            uploaded += (task['_uploaded'] as int?) ?? 0;
            skipped += (task['_skipped'] as int?) ?? 0;
          } catch (e2) {
            if (mounted) _showSnack('Upload error: $e2');
          }
        } else {
          skipped++;
        }
      } catch (e) {
        if (mounted) _showSnack('Upload error: $e');
      }
      completedBytes += itemBytes;
      if (mounted) setState(() => _syncBytesDone = completedBytes);
    }
    _queueRunning = false;
    if (mounted) {
      setState(() {
        _syncing = false;
        _syncCurrent = 0;
        _syncTotal = 0;
        _syncBytesDone = 0;
        _syncBytesTotal = 0;
      });
      _showSnack('Queue done: $uploaded uploaded • $skipped skipped');
      unawaited(_refreshAll());
    }
  }

  Future<void> _downloadSelectedPhotos() async {
    if (_selectedPhotoIds.isEmpty) return;
    await Permission.storage.request();
    final dlDir = Directory('/storage/emulated/0/Download/NodeCloud');
    if (!await dlDir.exists()) {
      await dlDir.create(recursive: true);
    }
    final ids = _selectedPhotoIds.toList();
    _showSnack('Downloading ${ids.length} item(s) to Download/NodeCloud...');
    int ok = 0;
    for (int i = 0; i < ids.length; i++) {
      final pid = ids[i];
      try {
        final item = _photoItems.firstWhere(
          (e) => e['id'] == pid,
          orElse: () => null,
        );
        final fname = (item?['filename'] as String?) ?? 'media_$pid.jpg';
        NotificationService.showDownloadProgress(
          id: 7701,
          title: 'Downloading Gallery (${i + 1}/${ids.length})',
          body: fname,
          progress: ((i / ids.length) * 100).round(),
        );
        final resp = await _api.mediaHttpClient.get(
          Uri.parse(_api.photoFullUrl(pid)),
          headers: _api.authHeaders,
        );
        if (resp.statusCode == 200) {
          await File('${dlDir.path}/$fname').writeAsBytes(resp.bodyBytes);
          ok++;
        }
      } catch (e) {
        if (mounted) _showSnack('Download error: $e');
      }
    }
    NotificationService.showDownloadDone(
      id: 7701,
      title: 'Gallery Download Complete',
      body: 'Saved $ok/${ids.length} item(s) to Download/NodeCloud',
    );
    if (mounted) {
      setState(() {
        _selectingPhotos = false;
        _selectedPhotoIds.clear();
      });
      _showSnack('Saved $ok file(s) to Download/NodeCloud');
    }
  }

  Future<void> _scanPhonePhotos() async {
    if (kIsWeb || !Platform.isAndroid) {
      _showSnack('Phone scan is only available on Android');
      return;
    }
    if (_currentDrive == null) return;
    await [Permission.photos, Permission.videos, Permission.storage].request();
    final dirs = [
      Directory('/storage/emulated/0/DCIM'),
      Directory('/storage/emulated/0/Pictures'),
      Directory('/storage/emulated/0/Movies'),
      Directory(
        '/storage/emulated/0/Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Images',
      ),
      Directory(
        '/storage/emulated/0/Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Video',
      ),
    ];
    const exts = {
      '.jpg',
      '.jpeg',
      '.png',
      '.webp',
      '.heic',
      '.heif',
      '.gif',
      '.bmp',
      '.mp4',
      '.mov',
      '.mkv',
      '.webm',
      '.avi',
      '.m4v',
      '.3gp',
    };
    const skipDirTokens = [
      '/.',
      '\\.',
      '/sent',
      '\\sent',
      'thumbnails',
      '.trash',
      '.statuses',
      'stickers',
      'cache',
      'temp',
    ];
    final seenPaths = <String>{};
    final seenNameSize = <String>{};
    final candidates = <Map<String, dynamic>>[];
    for (final d in dirs) {
      if (await d.exists()) {
        try {
          await for (final ent in d.list(recursive: true, followLinks: false)) {
            if (ent is File) {
              final p = ent.path;
              final lower = p.toLowerCase();
              if (skipDirTokens.any(lower.contains)) continue;
              if (!exts.any(lower.endsWith) || !seenPaths.add(p)) continue;
              final fname = p.split(Platform.pathSeparator).last;
              int sz = 0;
              try {
                sz = ent.lengthSync();
              } catch (_) {}
              if (sz == 0) continue;
              if (!seenNameSize.add('${fname.toLowerCase()}:$sz')) continue;
              candidates.add({'path': p, 'filename': fname, 'size': sz});
            }
          }
        } catch (_) {}
      }
    }
    if (candidates.isEmpty) {
      _showSnack('No photos/videos found in Gallery folders');
      return;
    }
    _showSnack('Checking ${candidates.length} items for duplicates...');
    final newPaths = await _api.filterNewPhotos(candidates);
    if (newPaths.isEmpty) {
      _showSnack('All ${candidates.length} items are already backed up');
      return;
    }
    _runBackgroundPhotoUpload(newPaths);
  }

  Future<void> _scanPhonePdfs() async {
    if (kIsWeb || !Platform.isAndroid) {
      _showSnack('Phone PDF scan is only available on Android');
      return;
    }
    if (_currentDrive == null) return;
    await Permission.storage.request();
    final dirs = [
      Directory('/storage/emulated/0/Download'),
      Directory('/storage/emulated/0/Documents'),
    ];
    final found = <String>[];
    for (final d in dirs) {
      if (await d.exists()) {
        await for (final ent in d.list(recursive: true, followLinks: false)) {
          if (ent is File && ent.path.toLowerCase().endsWith('.pdf')) {
            found.add(ent.path);
          }
        }
      }
    }
    if (found.isEmpty) {
      _showSnack('No PDFs found in Download/Documents');
      return;
    }
    try {
      await _api.mkdir(_currentDrive!, '', 'PDFs');
    } catch (_) {}
    _showSnack('Uploading ${found.length} PDF(s) to PDFs/...');
    await _api.uploadFilePaths(_currentDrive!, 'PDFs', found);
    _showSnack('Uploaded ${found.length} PDF(s) to PDFs/');
    await _loadFiles();
  }

  Future<void> _pickAndUploadPdfs() async {
    if (_currentDrive == null) return;
    final files = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['pdf'],
    );
    if (files.isEmpty) return;
    try {
      await _api.mkdir(_currentDrive!, '', 'PDFs');
    } catch (_) {}
    _showSnack('Uploading ${files.length} PDF(s)...');
    await _api.uploadFiles(_currentDrive!, 'PDFs', files);
    _showSnack('PDF upload complete');
    await _loadFiles();
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating),
      );
  }

  Future<void> _autoDiscoverIp() async {
    if (_discoveringIp) return;
    setState(() => _discoveringIp = true);
    _showSnack('Scanning local network for server...');
    try {
      final found = await _api.autoDiscoverServer();
      if (!mounted) return;
      if (found != null) {
        _showSnack('Connected to $found');
        await _refreshAll();
      } else {
        _showSnack('Server not found on hotspot/LAN');
      }
    } finally {
      if (mounted) setState(() => _discoveringIp = false);
    }
  }

  Future<void> _openServerDialog({String? promptReason}) {
    return showServerConfigDialog(
      context: context,
      api: _api,
      discoveringIp: _discoveringIp,
      onAutoDiscover: _autoDiscoverIp,
      onSaved: _refreshAll,
      promptReason: promptReason,
    );
  }

  Future<void> _scanPairingQr() async {
    final scanned = await Navigator.of(context).push<Map<String, String>>(
      MaterialPageRoute(builder: (_) => const QrPairingScreen()),
    );
    if (scanned == null || !mounted) return;
    try {
      await _api.applyPairing(
        url: scanned['local_url'] ?? scanned['url'] ?? '',
        remoteUrl: scanned['remote_url'] ?? '',
        syncPointerUrl: scanned['sync_pointer_url'] ?? '',
        syncKey: scanned['sync_key'] ?? '',
        token: scanned['token']!,
        serverId: scanned['server_id'] ?? '',
        role: scanned['role'] ?? 'admin',
        device: scanned['device'] ?? 'Device',
        certSha256: scanned['tls_fingerprint'] ?? scanned['cert_sha256'] ?? '',
        profileId: int.tryParse(scanned['profile_id'] ?? ''),
        profileName: scanned['profile_name'] ?? '',
        tailcatAddress: scanned['tailcat_address'] ?? '',
        pairedDeviceId: int.tryParse(scanned['device_id'] ?? ''),
      );
      await _api.ensureAndRegisterHardwareKey();
      await _api.fetchAuthMe();
      await _api.getStorage();
      await _refreshAll();
      _showSnack('Paired as ${scanned['device']}');
    } catch (e) {
      _showSnack('QR verify failed: $e');
    }
  }

  Future<void> _showServerIdentityMismatchDialog(
    ServerIdentityMismatchException e,
  ) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: Colors.redAccent),
            SizedBox(width: 8),
            Expanded(child: Text('Server Identity Mismatch')),
          ],
        ),
        content: Text(
          'The server at ${_api.baseUrl} responded with "${e.serverName}" '
          '(${e.actualServerId.substring(0, e.actualServerId.length > 8 ? 8 : e.actualServerId.length)}), '
          'which does not match your paired server '
          '(${e.expectedServerId.substring(0, e.expectedServerId.length > 8 ? 8 : e.expectedServerId.length)}).\n\n'
          'Credentials were NOT sent to protect your token.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          OutlinedButton.icon(
            onPressed: () {
              Navigator.pop(ctx);
              _scanPairingQr();
            },
            icon: const Icon(Icons.qr_code_scanner, size: 16),
            label: const Text('Scan New QR'),
          ),
        ],
      ),
    );
  }

  Future<void> _clearLocalCache() async {
    await _api.clearLocalMediaCache();
    _showSnack('Local media cache cleared');
  }

  Future<void> _unpairDevice() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Unpair Device?'),
        content: const Text(
          'This erases the stored API token, server identity, and cached media thumbnails on this phone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Unpair'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await _offlineMusic.clearCurrentProfile();
    await _api.unpairAndClearCache();
    if (!mounted) return;
    setState(() {
      _tabIndex = 0;
      _drives = [];
      _dashboard = {};
      _storageHealth = {};
      _photoItems = [];
      _photoGroups = [];
      _files = [];
      _musicHome = {};
      _musicLibrary = [];
      _playlists = [];
      _authError = true;
      _error = 'Device unpaired';
    });
    _showSnack('Device unpaired and cache cleared');
  }

  Future<void> _deleteSelectedPhotos() async {
    if (_selectedPhotoIds.isEmpty) return;
    final count = _selectedPhotoIds.length;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete Photos'),
        content: Text('Delete $count selected item(s) permanently?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      final deleted = await _api.deletePhotos(_selectedPhotoIds.toList());
      setState(() {
        _selectingPhotos = false;
        _selectedPhotoIds.clear();
      });
      _showSnack('Deleted $deleted item(s)');
      await Future.wait([_loadPhotos(), _refreshAll()]);
    } catch (e) {
      _showSnack('Delete failed: $e');
    }
  }

  Future<void> _deleteSelectedFiles() async {
    if (_selectedFilePaths.isEmpty || _currentDrive == null) return;
    final count = _selectedFilePaths.length;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete Files'),
        content: Text('Delete $count selected item(s) permanently?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    for (final p in _selectedFilePaths.toList()) {
      await _api.deleteItem(_currentDrive!, p);
    }
    setState(() {
      _selectingFiles = false;
      _selectedFilePaths.clear();
    });
    _showSnack('Deleted $count item(s)');
    await Future.wait([_loadFiles(), _refreshAll()]);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _skippedSub?.cancel();
    _authSub?.cancel();
    _downloadPollTimer?.cancel();
    _photosScrollCtrl.dispose();
    _api.endpointManager.removeListener(_onEndpointChanged);
    _audio.removeListener(_onAudioChanged);
    _audio.dispose();
    super.dispose();
  }

  void _openGlobalSearch() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => GlobalSearchScreen(
          api: _api,
          audio: _audio,
          onJumpToFolder: (drive, folderPath) {
            setState(() {
              _currentDrive = drive;
              _currentPath = folderPath;
              _tabIndex = 3;
            });
            _loadFiles();
          },
        ),
      ),
    );
  }

  void _showQuickActionSheet() {
    showModalBottomSheet(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              title: Text(
                'Quick Actions',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
            if (!_api.isReadOnly) ...[
              ListTile(
                leading: const Icon(
                  Icons.upload_file_outlined,
                  color: Color(0xFF06B6D4),
                ),
                title: const Text('Upload Files'),
                onTap: () {
                  Navigator.pop(ctx);
                  _pickAndUploadFiles();
                },
              ),
              ListTile(
                leading: const Icon(
                  Icons.sync_outlined,
                  color: Color(0xFFA855F7),
                ),
                title: const Text('Sync Photos / Videos'),
                onTap: () {
                  Navigator.pop(ctx);
                  _pickAndSyncPhotos();
                },
              ),
            ],
            if (!_api.isReadOnly && !_api.isUploadOnly)
              ListTile(
                leading: const Icon(
                  Icons.download_for_offline_outlined,
                  color: Color(0xFFEF4444),
                ),
                title: const Text('YouTube / YT Music Downloader'),
                onTap: () {
                  Navigator.pop(ctx);
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => DownloaderScreen(api: _api),
                    ),
                  );
                },
              ),
            ListTile(
              leading: const Icon(
                Icons.qr_code_scanner,
                color: Color(0xFF4ADE80),
              ),
              title: const Text('Scan Pairing QR'),
              onTap: () {
                Navigator.pop(ctx);
                _scanPairingQr();
              },
            ),
            if (!_api.isReadOnly)
              ListTile(
                leading: const Icon(
                  Icons.swap_vert_rounded,
                  color: Color(0xFF38BDF8),
                ),
                title: const Text('Transfers Queue'),
                onTap: () {
                  Navigator.pop(ctx);
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => TransfersScreen(queue: _transfers),
                    ),
                  );
                },
              ),
          ],
        ),
      ),
    );
  }

  Color get _mutedBg => AppColors.mutedBg(widget.isDark);
  Color get _mutedFg => AppColors.mutedFg(widget.isDark);

  @override
  Widget build(BuildContext context) {
    final activeDrive = _drives.cast<Map<String, dynamic>?>().firstWhere(
      (d) => d?['drive'] == _currentDrive,
      orElse: () =>
          _drives.isNotEmpty ? _drives.first as Map<String, dynamic> : null,
    );

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_cardsExpanded) {
          setState(() => _cardsExpanded = false);
          return;
        }
        if (_selectingPhotos) {
          setState(() {
            _selectingPhotos = false;
            _selectedPhotoIds.clear();
          });
          return;
        }
        if (_selectingFiles) {
          setState(() {
            _selectingFiles = false;
            _selectedFilePaths.clear();
          });
          return;
        }
        if (_tabIndex == 3 && _currentPath.isNotEmpty) {
          final parts = _currentPath
              .split('/')
              .where((p) => p.isNotEmpty)
              .toList();
          if (parts.isNotEmpty) parts.removeLast();
          setState(() => _currentPath = parts.join('/'));
          _loadFiles();
          return;
        }
        if (_tabIndex != 0) {
          setState(() => _tabIndex = 0);
          return;
        }
        final now = DateTime.now();
        if (_lastBackPress == null ||
            now.difference(_lastBackPress!) > const Duration(seconds: 2)) {
          _lastBackPress = now;
          _showSnack('Press back again to exit');
        } else {
          SystemNavigator.pop();
        }
      },
      child: LayoutBuilder(
        builder: (context, constraints) {
          final bodyContent = SafeArea(
            bottom: false,
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1180),
                child: Column(
                  children: [
                    if (_error != null)
                      Container(
                        margin: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 6,
                        ),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: Colors.red.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                _signatureError
                                    ? 'This browser needs its own Admin QR token; the current token requires a signature from another device.'
                                    : _authError
                                    ? 'API Token required for ${_api.baseUrl}'
                                    : 'Offline or unreachable: ${_api.baseUrl}',
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: Colors.redAccent,
                                ),
                              ),
                            ),
                            if (_authError || _signatureError)
                              TextButton(
                                onPressed: () => _openServerDialog(
                                  promptReason: _signatureError
                                      ? 'This token belongs to a signed device. Pair this browser with its own token from the PC Admin QR; keep the phone token on your phone.'
                                      : 'Enter API token from Admin QR',
                                ),
                                child: Text(
                                  _signatureError
                                      ? 'Pair Browser'
                                      : 'Enter Token',
                                ),
                              )
                            else
                              TextButton(
                                onPressed: _discoveringIp
                                    ? null
                                    : _autoDiscoverIp,
                                child: Text(
                                  _discoveringIp ? 'Finding...' : 'Auto-Find',
                                ),
                              ),
                            TextButton(
                              onPressed: _refreshAll,
                              child: const Text('Retry'),
                            ),
                          ],
                        ),
                      ),
                    Expanded(
                      child: AnimatedSwitcher(
                        duration: const Duration(milliseconds: 280),
                        transitionBuilder: (child, anim) {
                          return AnimatedBuilder(
                            animation: anim,
                            builder: (_, _) {
                              final blur = (1.0 - anim.value) * 8.0;
                              return ImageFiltered(
                                imageFilter: ImageFilter.blur(
                                  sigmaX: blur,
                                  sigmaY: blur,
                                ),
                                child: FadeTransition(
                                  opacity: anim,
                                  child: child,
                                ),
                              );
                            },
                          );
                        },
                        child: _buildActiveScreen(activeDrive),
                      ),
                    ),
                    AnimatedSwitcher(
                      duration: const Duration(milliseconds: 260),
                      transitionBuilder: (child, anim) {
                        return AnimatedBuilder(
                          animation: anim,
                          builder: (_, _) {
                            final blur = (1.0 - anim.value) * 8.0;
                            return ImageFiltered(
                              imageFilter: ImageFilter.blur(
                                sigmaX: blur,
                                sigmaY: blur,
                              ),
                              child: FadeTransition(
                                opacity: anim,
                                child: SlideTransition(
                                  position:
                                      Tween<Offset>(
                                        begin: const Offset(0, 0.25),
                                        end: Offset.zero,
                                      ).animate(
                                        CurvedAnimation(
                                          parent: anim,
                                          curve: Curves.easeOutCubic,
                                        ),
                                      ),
                                  child: child,
                                ),
                              ),
                            );
                          },
                        );
                      },
                      child: _audio.currentTrack != null
                          ? KeyedSubtree(
                              key: const ValueKey('mini_player'),
                              child: MiniPlayerBar(
                                audio: _audio,
                                api: _api,
                                mutedBg: _mutedBg,
                                mutedFg: _mutedFg,
                                onTap: () {
                                  showModalBottomSheet(
                                    context: context,
                                    isScrollControlled: true,
                                    backgroundColor: const Color(0xFF09090B),
                                    builder: (_) => NowPlayingSheet(
                                      audio: _audio,
                                      api: _api,
                                    ),
                                  );
                                },
                              ),
                            )
                          : const SizedBox.shrink(key: ValueKey('no_player')),
                    ),
                  ],
                ),
              ),
            ),
          );

          return Scaffold(
            body: bodyContent,
            bottomNavigationBar: _api.isReadOnly || _tabIndex != 0
                ? null
                : SafeArea(
                    top: false,
                    child: SizedBox(
                      height: 62,
                      child: Center(
                        child: Tooltip(
                          message: 'Quick Actions',
                          child: Material(
                            color: AppColors.accent,
                            shape: const CircleBorder(),
                            elevation: 2,
                            child: InkWell(
                              customBorder: const CircleBorder(),
                              onTap: _showQuickActionSheet,
                              child: const SizedBox(
                                width: 48,
                                height: 48,
                                child: Icon(
                                  Icons.add_rounded,
                                  color: Colors.black,
                                  size: 28,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
          );
        },
      ),
    );
  }

  Widget _buildActiveScreen(Map<String, dynamic>? activeDrive) {
    switch (_tabIndex) {
      case 0:
        return HomeScreen(
          api: _api,
          audio: _audio,
          transferQueue: _transfers,
          drives: _drives,
          activeDrive: activeDrive,
          dashboard: _dashboard,
          storageHealth: _storageHealth,
          activeDownloadJobs: _activeDownloadJobs,
          loading: _loading,
          authError: _authError,
          error: _error,
          cardsExpanded: _cardsExpanded,
          carouselIndex: _carouselIndex,
          syncing: _syncing,
          syncCurrent: _syncCurrent,
          syncTotal: _syncTotal,
          syncLabel: _syncLabel,
          syncBytesDone: _syncBytesDone,
          syncBytesTotal: _syncBytesTotal,
          mutedBg: _mutedBg,
          mutedFg: _mutedFg,
          onRefresh: _refreshAll,
          onOpenServerDialog: () => _openServerDialog(),
          onOpenSearch: _openGlobalSearch,
          onOpenSettings: () => setState(() {
            _cardsExpanded = false;
            _tabIndex = 6;
          }),
          onOpenGallery: () => _openApp(1, _loadPhotos),
          onOpenPhoto: (photoId, drive) {
            setState(() {
              if (drive != null && drive.isNotEmpty) {
                _currentDrive = drive;
              }
              _initialPhotoId = photoId;
            });
            _openApp(1, _loadPhotos);
          },
          onOpenMusic: () => _openApp(
            4,
            () => Future.wait([_loadMusicHome('7d'), _loadMusicLibrary('')]),
          ),
          onOpenVideos: () => _openApp(2, null),
          onOpenFiles: () => _openApp(3, _loadFiles),
          onSync: _pickAndSyncPhotos,
          onUpload: _pickAndUploadFiles,
          onScanPhone: _scanPhonePhotos,
          onExpandCards: () => setState(() => _cardsExpanded = true),
          onCarouselPageChanged: (i) => setState(() => _carouselIndex = i),
          onSelectDrive: (driveName) {
            setState(() {
              _currentDrive = driveName;
              _currentPath = '';
              _cardsExpanded = false;
            });
            _refreshAll();
          },
          onLongPressDrive: (idx) => setState(() {
            _carouselIndex = idx;
            _cardsExpanded = true;
          }),
          onShowSnack: _showSnack,
          onCancelSync: _cancelUploadQueue,
        );
      case 1:
        return PhotosScreen(
          api: _api,
          activeDrive: _currentDrive,
          photoTotal: _photoTotal,
          photoGroups: _photoGroups,
          photoItems: _photoItems,
          scrollController: _photosScrollCtrl,
          appLoading: _appLoading,
          selectingPhotos: _selectingPhotos,
          selectedPhotoIds: _selectedPhotoIds,
          mutedBg: _mutedBg,
          mutedFg: _mutedFg,
          initialPhotoId: _initialPhotoId,
          onInitialPhotoOpened: () => setState(() => _initialPhotoId = null),
          onBack: () => setState(() => _tabIndex = 0),
          onRefresh: _loadPhotos,
          onSync: _pickAndSyncPhotos,
          onToggleSelect: (id) {
            setState(() {
              if (_selectedPhotoIds.contains(id)) {
                _selectedPhotoIds.remove(id);
                if (_selectedPhotoIds.isEmpty) _selectingPhotos = false;
              } else {
                _selectingPhotos = true;
                _selectedPhotoIds.add(id);
              }
            });
          },
          onEnterSelection: () => setState(() => _selectingPhotos = true),
          onSelectAllToggle: () {
            setState(() {
              if (_selectedPhotoIds.length == _photoItems.length) {
                _selectedPhotoIds.clear();
                _selectingPhotos = false;
              } else {
                _selectedPhotoIds.addAll(
                  _photoItems.map((p) => p['id'] as int),
                );
              }
            });
          },
          onCancelSelection: () => setState(() {
            _selectingPhotos = false;
            _selectedPhotoIds.clear();
          }),
          onDownloadSelected: _downloadSelectedPhotos,
          onDeleteSelected: _deleteSelectedPhotos,
          onAfterSingleDelete: () =>
              Future.wait([_loadPhotos(), _refreshAll()]),
        );
      case 2:
        return VideosScreen(
          api: _api,
          activeDrive: _currentDrive,
          onBack: () => setState(() => _tabIndex = 0),
          onAddVideos: (files) =>
              _runBackgroundFileUpload('Media', files, isVideo: true),
        );
      case 3:
        return FilesScreen(
          api: _api,
          currentDrive: _currentDrive,
          currentPath: _currentPath,
          files: _files,
          clipboard: _clipboard,
          appLoading: _appLoading,
          selectingFiles: _selectingFiles,
          selectedFilePaths: _selectedFilePaths,
          mutedBg: _mutedBg,
          mutedFg: _mutedFg,
          onBack: () => setState(() => _tabIndex = 0),
          onRefresh: _loadFiles,
          onOpenFolder: (relPath) {
            setState(() => _currentPath = relPath);
            _loadFiles();
          },
          onPlayAudio: (track) => _audio.playFromQueue(track, []),
          onToggleSelect: (relPath) {
            setState(() {
              if (_selectedFilePaths.contains(relPath)) {
                _selectedFilePaths.remove(relPath);
                if (_selectedFilePaths.isEmpty) _selectingFiles = false;
              } else {
                _selectingFiles = true;
                _selectedFilePaths.add(relPath);
              }
            });
          },
          onEnterSelection: () => setState(() => _selectingFiles = true),
          onSelectAllToggle: () {
            setState(() {
              if (_selectedFilePaths.length == _files.length) {
                _selectedFilePaths.clear();
                _selectingFiles = false;
              } else {
                _selectedFilePaths.addAll(
                  _files.map((f) => f['relative_path'] as String),
                );
              }
            });
          },
          onCancelSelection: () => setState(() {
            _selectingFiles = false;
            _selectedFilePaths.clear();
          }),
          onDeleteSelected: _deleteSelectedFiles,
          onCancelClipboard: () => setState(() => _clipboard = null),
          onSetClipboard: (clip) => setState(() => _clipboard = clip),
          onPaste: () async {
            final clip = _clipboard!;
            await _api.moveItem(
              clip['drive']!,
              clip['path']!,
              _currentDrive!,
              _currentPath,
            );
            setState(() => _clipboard = null);
            await _loadFiles();
          },
          onScanPdfs: _scanPhonePdfs,
          onAddPdfs: _pickAndUploadPdfs,
          onUploadFiles: _pickAndUploadFiles,
          onAfterDeleteItem: () => Future.wait([_loadFiles(), _refreshAll()]),
          hasMoreFiles: _hasMoreFiles,
          loadingMoreFiles: _loadingMoreFiles,
          onLoadMoreFiles: _loadMoreFiles,
        );
      case 4:
        return MusicScreen(
          api: _api,
          audio: _audio,
          offlineMusic: _offlineMusic,
          musicHome: _musicHome,
          musicLibrary: _musicLibrary,
          playlists: _playlists,
          appLoading: _appLoading,
          mutedBg: _mutedBg,
          mutedFg: _mutedFg,
          onBack: () => setState(() => _tabIndex = 0),
          onLoadMusicHome: _loadMusicHome,
          onLoadMusicLibrary: _loadMusicLibrary,
          onLoadPlaylists: _loadPlaylists,
          onRefreshMusic: (range, query) async {
            setState(() => _appLoading = true);
            try {
              await _api.scanMusic();
              await Future.wait([
                _loadMusicHome(range),
                _loadMusicLibrary(query),
                _loadPlaylists(),
              ]);
              if (mounted) _showSnack('Music refreshed');
            } catch (e) {
              if (mounted) _showSnack('Refresh failed: $e');
            } finally {
              if (mounted) setState(() => _appLoading = false);
            }
          },
          onShowSnack: _showSnack,
        );
      default:
        return SettingsScreen(
          isDark: widget.isDark,
          bgStyle: widget.bgStyle,
          api: _api,
          drivesCount: _drives.length,
          discoveringIp: _discoveringIp,
          mutedBg: _mutedBg,
          mutedFg: _mutedFg,
          onBack: () => setState(() => _tabIndex = 0),
          onToggleTheme: widget.onToggleTheme,
          onChangeBg: widget.onChangeBg,
          onOpenServerDialog: () => _openServerDialog(),
          onScanQr: _scanPairingQr,
          onAutoDiscover: _autoDiscoverIp,
          onClearCache: _clearLocalCache,
          onUnpair: _unpairDevice,
          appLock: widget.appLock,
          offlineMusic: _offlineMusic,
          audio: _audio,
          transferQueue: _transfers,
        );
    }
  }
}
