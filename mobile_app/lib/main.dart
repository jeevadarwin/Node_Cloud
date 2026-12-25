import 'dart:async';
import 'dart:io';
import 'dart:ui';
import 'package:audio_service/audio_service.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:media_kit/media_kit.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'core/app_theme.dart';
import 'screens/apps_screen.dart';
import 'screens/files_screen.dart';
import 'screens/home_screen.dart';
import 'screens/music_screen.dart';
import 'screens/photos_screen.dart';
import 'screens/settings_screen.dart';
import 'screens/videos_screen.dart';
import 'services/api_client.dart';
import 'services/audio_controller.dart';
import 'services/notification_service.dart';
import 'widgets/dialogs.dart';
import 'widgets/mini_player.dart';

NodeCloudAudioHandler? globalAudioHandler;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  globalAudioHandler = await AudioService.init(
    builder: () => NodeCloudAudioHandler(),
    config: const AudioServiceConfig(
      androidNotificationChannelId: 'com.localcloud.local_cloud_app.channel.audio',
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

  @override
  void initState() {
    super.initState();
    _loadAppearance();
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
      home: CloudShell(
        isDark: _darkMode,
        bgStyle: _bgStyle,
        onToggleTheme: _toggleTheme,
        onChangeBg: _setBgStyle,
      ),
    );
  }
}

class CloudShell extends StatefulWidget {
  final bool isDark;
  final String bgStyle;
  final VoidCallback onToggleTheme;
  final ValueChanged<String> onChangeBg;

  const CloudShell({
    super.key,
    required this.isDark,
    required this.bgStyle,
    required this.onToggleTheme,
    required this.onChangeBg,
  });

  @override
  State<CloudShell> createState() => _CloudShellState();
}

class _CloudShellState extends State<CloudShell> {
  final CloudApiClient _api = CloudApiClient();
  late final AudioController _audio;

  int _tabIndex = 0; // 0: Home, 1: Photos, 2: Media, 3: Files, 4: Music, 5: Apps, 6: Settings
  bool _cardsExpanded = false;
  int _carouselIndex = 0;

  List<dynamic> _drives = [];
  String? _currentDrive;
  bool _loading = true;
  bool _authError = false;
  String? _error;
  bool _discoveringIp = false;

  // Photos & Upload Queue
  int _photoTotal = 0;
  List<dynamic> _photoGroups = [];
  List<dynamic> _photoItems = [];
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
  Map<String, String>? _clipboard;
  bool _selectingFiles = false;
  final Set<String> _selectedFilePaths = {};
  DateTime? _lastBackPress;

  // Music
  Map<String, dynamic> _musicHome = {};
  List<dynamic> _musicLibrary = [];
  List<dynamic> _playlists = [];

  @override
  void initState() {
    super.initState();
    _audio = AudioController(_api, audioHandler: globalAudioHandler);
    _audio.addListener(_onAudioChanged);
    _photosScrollCtrl.addListener(() {
      if (_photosScrollCtrl.position.pixels >= _photosScrollCtrl.position.maxScrollExtent - 350) {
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

  Future<void> _init() async {
    if (!kIsWeb && Platform.isAndroid) {
      if (await Permission.notification.isDenied) {
        await Permission.notification.request();
      }
    }
    await _api.loadSavedUrl();
    await _refreshAll();
  }

  Future<void> _refreshAll() async {
    setState(() {
      _loading = true;
      _error = null;
      _authError = false;
    });
    try {
      final drives = await _api.getStorage();
      _drives = drives;
      if (_currentDrive == null && drives.isNotEmpty) {
        final avail = drives.firstWhere(
          (d) => d['available'] == true,
          orElse: () => drives.first,
        );
        _currentDrive = avail['drive'] as String?;
      }
    } on UnauthorizedException catch (e) {
      _authError = true;
      _error = e.message;
      if (mounted) {
        Future.microtask(() => _openServerDialog(promptReason: 'Enter your Server API Token to connect'));
      }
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
          unawaited(_openServerDialog(promptReason: 'Enter a valid Server API Token'));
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
    if (_loadingMorePhotos || _currentDrive == null || _photoItems.length >= _photoTotal) return;
    _loadingMorePhotos = true;
    try {
      final data = await _api.getPhotos(_currentDrive!, limit: 60, offset: _photoItems.length);
      final moreItems = (data['items'] as List<dynamic>?) ?? [];
      final moreGroups = (data['groups'] as List<dynamic>?) ?? [];
      if (mounted && moreItems.isNotEmpty) {
        setState(() {
          _photoItems.addAll(moreItems);
          for (final mg in moreGroups) {
            final gMap = mg as Map<String, dynamic>;
            final existingIdx = _photoGroups.indexWhere((eg) => eg['date'] == gMap['date']);
            if (existingIdx >= 0) {
              (_photoGroups[existingIdx]['items'] as List<dynamic>).addAll(gMap['items'] as List<dynamic>);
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
    final items = await _api.getFiles(_currentDrive!, _currentPath);
    if (!mounted) return;
    setState(() => _files = items);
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
      if (mounted) setState(() => _musicLibrary = (data['tracks'] as List<dynamic>?) ?? []);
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
    _runBackgroundPhotoUpload(files.map((f) => f.path).whereType<String>().toList());
  }

  Future<void> _pickAndUploadFiles() async {
    if (_currentDrive == null) return;
    final files = await FilePicker.pickFiles();
    if (files.isEmpty) return;
    _runBackgroundFileUpload(_currentPath, files);
  }

  Future<void> _runBackgroundFileUpload(String destFolder, List<PlatformFile> files, {bool isVideo = false}) async {
    if (_currentDrive == null || files.isEmpty) return;
    int addedBytes = 0;
    for (final f in files) {
      int sz = 0;
      try {
        if (f.path != null) sz = File(f.path!).lengthSync();
      } catch (e) {
        if (mounted) _showSnack('Upload error: $e');
      }
      addedBytes += sz;
      _uploadQueue.add({
        'kind': 'file',
        'drive': _currentDrive!,
        'folder': destFolder,
        'file': f,
        'name': f.name,
        'bytes': sz,
        'isVideo': isVideo,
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
    final queuedPaths = _uploadQueue
        .where((q) => q['kind'] == 'photo')
        .map((q) => q['path'] as String?)
        .whereType<String>()
        .toSet();
    int addedBytes = 0;
    int addedCount = 0;
    for (final p in paths) {
      if (queuedPaths.contains(p)) continue;
      queuedPaths.add(p);
      int sz = 0;
      try {
        sz = File(p).lengthSync();
      } catch (_) {}
      addedBytes += sz;
      addedCount++;
      _uploadQueue.add({
        'kind': 'photo',
        'drive': _currentDrive!,
        'path': p,
        'name': p.split(Platform.pathSeparator).last,
        'bytes': sz,
      });
    }
    if (addedCount == 0) {
      _showSnack('Already in upload queue');
      return;
    }
    setState(() {
      _syncing = true;
      _syncTotal += addedCount;
      _syncBytesTotal += addedBytes;
    });
    _processUploadQueue();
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
        if (task['kind'] == 'photo') {
          final out = await _api.uploadPhotoPaths(
            task['drive'] as String,
            [task['path'] as String],
            onProgress: (sent, total) {
              if (!mounted) return;
              final scaled = total > 0 && itemBytes > 0 ? (sent * itemBytes / total).round() : sent;
              final done = completedBytes + scaled;
              setState(() => _syncBytesDone = _syncBytesTotal > 0 ? done.clamp(0, _syncBytesTotal) : done);
            },
          );
          uploaded += (out['uploaded_count'] as int?) ?? 0;
          skipped += (out['skipped_count'] as int?) ?? 0;
          await _loadPhotos();
        } else {
          await _api.uploadFiles(
            task['drive'] as String,
            task['folder'] as String,
            [task['file'] as PlatformFile],
            onProgress: (sent, total) {
              if (!mounted) return;
              final scaled = total > 0 && itemBytes > 0 ? (sent * itemBytes / total).round() : sent;
              final done = completedBytes + scaled;
              setState(() => _syncBytesDone = _syncBytesTotal > 0 ? done.clamp(0, _syncBytesTotal) : done);
            },
          );
          uploaded++;
          if (task['isVideo'] == true) await _api.scanVideos();
          await Future.wait([_loadFiles(), _loadPhotos()]);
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
        final item = _photoItems.firstWhere((e) => e['id'] == pid, orElse: () => null);
        final fname = (item?['filename'] as String?) ?? 'media_$pid.jpg';
        NotificationService.showDownloadProgress(
          id: 7701,
          title: 'Downloading Gallery (${i + 1}/${ids.length})',
          body: fname,
          progress: ((i / ids.length) * 100).round(),
        );
        final resp = await http.get(Uri.parse(_api.photoFullUrl(pid)));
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
      Directory('/storage/emulated/0/Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Images'),
      Directory('/storage/emulated/0/Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Video'),
    ];
    const exts = {
      '.jpg', '.jpeg', '.png', '.webp', '.heic', '.heif', '.gif', '.bmp',
      '.mp4', '.mov', '.mkv', '.webm', '.avi', '.m4v', '.3gp',
    };
    const skipDirTokens = ['/.', '\\.', '/sent', '\\sent', 'thumbnails', '.trash', '.statuses', 'stickers', 'cache', 'temp'];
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
    final files = await FilePicker.pickFiles(type: FileType.custom, allowedExtensions: ['pdf']);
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
      ..showSnackBar(SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating));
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

  Future<void> _deleteSelectedPhotos() async {
    if (_selectedPhotoIds.isEmpty) return;
    final count = _selectedPhotoIds.length;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete Photos'),
        content: Text('Delete $count selected item(s) permanently?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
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
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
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
    _photosScrollCtrl.dispose();
    _audio.removeListener(_onAudioChanged);
    _audio.dispose();
    super.dispose();
  }

  Color get _mutedBg => AppColors.mutedBg(widget.isDark);
  Color get _mutedFg => AppColors.mutedFg(widget.isDark);

  @override
  Widget build(BuildContext context) {
    final activeDrive = _drives.cast<Map<String, dynamic>?>().firstWhere(
          (d) => d?['drive'] == _currentDrive,
          orElse: () => _drives.isNotEmpty ? _drives.first as Map<String, dynamic> : null,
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
          final parts = _currentPath.split('/').where((p) => p.isNotEmpty).toList();
          if (parts.isNotEmpty) parts.removeLast();
          setState(() => _currentPath = parts.join('/'));
          _loadFiles();
          return;
        }
        if (_tabIndex == 1 || _tabIndex == 2 || _tabIndex == 3 || _tabIndex == 4) {
          setState(() => _tabIndex = 5);
          return;
        }
        if (_tabIndex != 0) {
          setState(() => _tabIndex = 0);
          return;
        }
        final now = DateTime.now();
        if (_lastBackPress == null || now.difference(_lastBackPress!) > const Duration(seconds: 2)) {
          _lastBackPress = now;
          _showSnack('Press back again to exit');
        } else {
          SystemNavigator.pop();
        }
      },
      child: Scaffold(
        body: SafeArea(
          bottom: false,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1180),
              child: Column(
                children: [
                  if (_error != null)
                    Container(
                      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.red.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              _authError
                                  ? 'API Token required for ${_api.baseUrl}'
                                  : 'Offline or unreachable: ${_api.baseUrl}',
                              style: const TextStyle(fontSize: 12, color: Colors.redAccent),
                            ),
                          ),
                          if (_authError)
                            TextButton(
                              onPressed: () => _openServerDialog(promptReason: 'Enter API token from server_secret.json'),
                              child: const Text('Enter Token'),
                            )
                          else
                            TextButton(
                              onPressed: _discoveringIp ? null : _autoDiscoverIp,
                              child: Text(_discoveringIp ? 'Finding...' : 'Auto-Find'),
                            ),
                          TextButton(onPressed: _refreshAll, child: const Text('Retry')),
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
                              imageFilter: ImageFilter.blur(sigmaX: blur, sigmaY: blur),
                              child: FadeTransition(opacity: anim, child: child),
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
                            imageFilter: ImageFilter.blur(sigmaX: blur, sigmaY: blur),
                            child: FadeTransition(
                              opacity: anim,
                              child: SlideTransition(
                                position: Tween<Offset>(
                                  begin: const Offset(0, 0.25),
                                  end: Offset.zero,
                                ).animate(CurvedAnimation(parent: anim, curve: Curves.easeOutCubic)),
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
                                  builder: (_) => NowPlayingSheet(audio: _audio, api: _api),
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
        ),
      ),
    );
  }

  Widget _buildActiveScreen(Map<String, dynamic>? activeDrive) {
    switch (_tabIndex) {
      case 0:
        return HomeScreen(
          api: _api,
          drives: _drives,
          activeDrive: activeDrive,
          loading: _loading,
          authError: _authError,
          cardsExpanded: _cardsExpanded,
          carouselIndex: _carouselIndex,
          photoTotal: _photoTotal,
          musicTrackCount: _musicLibrary.length,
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
          onOpenApps: () => setState(() => _tabIndex = 5),
          onOpenSettings: () => setState(() => _tabIndex = 6),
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
          photoTotal: _photoTotal,
          photoGroups: _photoGroups,
          photoItems: _photoItems,
          scrollController: _photosScrollCtrl,
          appLoading: _appLoading,
          selectingPhotos: _selectingPhotos,
          selectedPhotoIds: _selectedPhotoIds,
          mutedBg: _mutedBg,
          mutedFg: _mutedFg,
          onBack: () => setState(() => _tabIndex = 5),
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
                _selectedPhotoIds.addAll(_photoItems.map((p) => p['id'] as int));
              }
            });
          },
          onCancelSelection: () => setState(() {
            _selectingPhotos = false;
            _selectedPhotoIds.clear();
          }),
          onDownloadSelected: _downloadSelectedPhotos,
          onDeleteSelected: _deleteSelectedPhotos,
          onAfterSingleDelete: () => Future.wait([_loadPhotos(), _refreshAll()]),
        );
      case 2:
        return VideosScreen(
          api: _api,
          activeDrive: _currentDrive,
          onAddVideos: (files) => _runBackgroundFileUpload('Media', files, isVideo: true),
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
                _selectedFilePaths.addAll(_files.map((f) => f['relative_path'] as String));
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
            await _api.moveItem(clip['drive']!, clip['path']!, _currentDrive!, _currentPath);
            setState(() => _clipboard = null);
            await _loadFiles();
          },
          onScanPdfs: _scanPhonePdfs,
          onAddPdfs: _pickAndUploadPdfs,
          onUploadFiles: _pickAndUploadFiles,
          onAfterDeleteItem: () => Future.wait([_loadFiles(), _refreshAll()]),
        );
      case 4:
        return MusicScreen(
          api: _api,
          audio: _audio,
          musicHome: _musicHome,
          musicLibrary: _musicLibrary,
          playlists: _playlists,
          appLoading: _appLoading,
          mutedBg: _mutedBg,
          mutedFg: _mutedFg,
          onBack: () => setState(() => _tabIndex = 5),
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
      case 5:
        return AppsScreen(
          api: _api,
          audio: _audio,
          currentDrive: _currentDrive,
          mutedBg: _mutedBg,
          onBack: () => setState(() => _tabIndex = 0),
          onOpenGallery: () => _openApp(1, _loadPhotos),
          onOpenMedia: () => _openApp(2, null),
          onOpenFiles: () => _openApp(3, _loadFiles),
          onOpenMusic: () => _openApp(4, () => Future.wait([_loadMusicHome('7d'), _loadMusicLibrary('')])),
          onSync: _pickAndSyncPhotos,
          onUpload: _pickAndUploadFiles,
          onScanPhone: _scanPhonePhotos,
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
          onAutoDiscover: _autoDiscoverIp,
        );
    }
  }
}
