import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/app_theme.dart';
import '../services/api_client.dart';
import '../services/notification_service.dart';

class DownloaderScreen extends StatefulWidget {
  final CloudApiClient api;
  final VoidCallback? onOpenMusic;

  const DownloaderScreen({super.key, required this.api, this.onOpenMusic});

  @override
  State<DownloaderScreen> createState() => _DownloaderScreenState();
}

class _DownloaderScreenState extends State<DownloaderScreen>
    with WidgetsBindingObserver {
  final TextEditingController _urlCtrl = TextEditingController();
  final TextEditingController _folderCtrl = TextEditingController();

  bool _ytDlpOk = true;
  bool _ffmpegOk = true;
  String _wingetYtDlp = 'winget install yt-dlp.yt-dlp';
  String _wingetFfmpeg = 'winget install Gyan.FFmpeg';
  List<Map<String, dynamic>> _drives = [];
  String? _selectedDrive;
  String _mode = 'mixed';
  bool _downloadSubs = true;
  bool _ignoreArchive = false;
  bool _starting = false;
  bool _cleaning = false;

  static const _prefLastDrive = 'downloader_last_drive';
  static const _prefLastFolder = 'downloader_last_folder';

  String? _statusError;
  String? _jobsError;
  List<Map<String, dynamic>> _jobs = [];
  final Set<String> _notifiedDone = {};
  Timer? _pollTimer;
  bool _isForeground = true;
  bool _pollingJobs = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _restorePrefsAndLoad();
  }

  Future<void> _restorePrefsAndLoad() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedDrive = prefs.getString(_prefLastDrive);
      final savedFolder = prefs.getString(_prefLastFolder);
      if (mounted) {
        if (savedDrive != null && savedDrive.isNotEmpty) {
          _selectedDrive = savedDrive;
        }
        if (savedFolder != null && savedFolder.isNotEmpty) {
          _folderCtrl.text = savedFolder;
        }
      }
    } catch (_) {}
    await Future.wait([_loadStatus(), _loadJobs()]);
  }

  Future<void> _saveDriveFolderPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_selectedDrive != null && _selectedDrive!.isNotEmpty) {
        await prefs.setString(_prefLastDrive, _selectedDrive!);
      }
      await prefs.setString(_prefLastFolder, _folderCtrl.text.trim());
    } catch (_) {}
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _isForeground = state == AppLifecycleState.resumed;
    if (_isForeground) {
      _loadJobs();
    } else {
      _pollTimer?.cancel();
      _pollTimer = null;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _pollTimer?.cancel();
    _urlCtrl.dispose();
    _folderCtrl.dispose();
    super.dispose();
  }

  void _scheduleNextPoll() {
    _pollTimer?.cancel();
    if (!_isForeground || !mounted) return;
    final hasActive = _jobs.any((j) {
      final st = j['status'] as String? ?? '';
      return st == 'running' || st == 'queued';
    });
    final delay = hasActive
        ? const Duration(seconds: 2)
        : const Duration(seconds: 15);
    _pollTimer = Timer(delay, () {
      if (mounted && _isForeground) {
        _loadJobs();
      }
    });
  }

  Future<void> _loadStatus() async {
    try {
      final st = await widget.api.getDownloaderStatus();
      if (!mounted) return;
      final drives = (st['drives'] as List<dynamic>? ?? [])
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      setState(() {
        _statusError = null;
        _ytDlpOk = st['yt_dlp_available'] == true;
        _ffmpegOk = st['ffmpeg_available'] == true;
        _wingetYtDlp = (st['winget_yt_dlp'] as String?) ?? _wingetYtDlp;
        _wingetFfmpeg = (st['winget_ffmpeg'] as String?) ?? _wingetFfmpeg;
        _drives = drives;
        final curValid =
            _selectedDrive != null &&
            drives.any(
              (d) => d['drive'] == _selectedDrive && d['available'] == true,
            );
        if (!curValid && drives.isNotEmpty) {
          final avail = drives.firstWhere(
            (d) => d['available'] == true,
            orElse: () => drives.first,
          );
          _selectedDrive = avail['drive'] as String?;
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _statusError = 'Status check failed: $e');
    }
  }

  Future<void> _loadJobs() async {
    if (_pollingJobs) return;
    _pollingJobs = true;
    try {
      final raw = await widget.api.getDownloadJobsStrict();
      if (!mounted) return;
      final list = raw.map((e) => Map<String, dynamic>.from(e as Map)).toList();
      setState(() {
        _jobsError = null;
        _jobs = list;
      });
      for (final j in list) {
        final jid = (j['job_id'] as String?) ?? '';
        final notifId = jid.hashCode & 0x7fffffff;
        final status = j['status'] as String? ?? '';
        final pct = ((j['progress_percent'] as num?) ?? 0).round();
        final item = (j['current_item'] as String?) ?? 'Downloading...';
        if (status == 'running') {
          NotificationService.showDownloadProgress(
            id: notifId,
            title: 'Downloading ($pct%)',
            body: item,
            progress: pct,
          );
        } else if ((status == 'completed' ||
                status == 'completed_with_errors' ||
                status == 'failed') &&
            !_notifiedDone.contains(jid)) {
          _notifiedDone.add(jid);
          NotificationService.showDownloadDone(
            id: notifId,
            title: status == 'completed'
                ? 'Download Complete'
                : 'Download Finished with Issues',
            body:
                '${j['downloaded_count'] ?? 0} downloaded • ${j['output_folder'] ?? ''}',
          );
        }
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _jobsError = 'Failed to load queue: $e');
    } finally {
      _pollingJobs = false;
      _scheduleNextPoll();
    }
  }

  Future<void> _previewAndRunCleanup() async {
    setState(() => _cleaning = true);
    try {
      final preview = await widget.api.cleanupDownloads(dryRun: true);
      if (!mounted) return;
      setState(() => _cleaning = false);
      final candidates = (preview['candidates'] as List<dynamic>? ?? [])
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      final totalBytes =
          (preview['total_reclaimable_bytes'] as num?)?.toInt() ?? 0;

      if (candidates.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('No broken or partial download files found.'),
          ),
        );
        return;
      }

      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('Clean ${candidates.length} Broken Files?'),
          content: SizedBox(
            width: double.maxFinite,
            height: 260,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Reclaimable space: ${AppFormatters.fmtBytes(totalBytes)}',
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 10),
                Expanded(
                  child: ListView.builder(
                    itemCount: candidates.length,
                    itemBuilder: (_, i) {
                      final c = candidates[i];
                      return ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(
                          Icons.broken_image_outlined,
                          size: 18,
                          color: Colors.amber,
                        ),
                        title: Text(
                          c['filename'] as String? ?? '',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: Text(
                          AppFormatters.fmtBytes(
                            (c['size_bytes'] as num?)?.toInt() ?? 0,
                          ),
                          style: const TextStyle(fontSize: 12),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Delete Broken Files'),
            ),
          ],
        ),
      );

      if (confirmed == true) {
        setState(() => _cleaning = true);
        final res = await widget.api.cleanupDownloads(dryRun: false);
        if (!mounted) return;
        setState(() => _cleaning = false);
        final freed = (res['freed_bytes'] as num?)?.toInt() ?? 0;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Cleaned ${res['matched_count'] ?? 0} files (${AppFormatters.fmtBytes(freed)})',
            ),
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _cleaning = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Cleanup error: $e')));
    }
  }

  Future<void> _pickDownloadFolder() async {
    if (_selectedDrive == null) return;
    String curPath = _folderCtrl.text.trim();
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlgState) => AlertDialog(
          title: Text(
            'Select Path (${_selectedDrive!})',
            style: const TextStyle(fontSize: 16),
          ),
          content: SizedBox(
            width: double.maxFinite,
            height: 300,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  curPath.isEmpty ? '/ (Drive Root)' : '/$curPath',
                  style: const TextStyle(color: AppColors.accent, fontSize: 12),
                ),
                const SizedBox(height: 8),
                if (curPath.isNotEmpty)
                  ListTile(
                    dense: true,
                    leading: const Icon(Icons.arrow_upward, size: 18),
                    title: const Text('.. (Up)'),
                    onTap: () {
                      final parts = curPath
                          .split('/')
                          .where((p) => p.isNotEmpty)
                          .toList();
                      if (parts.isNotEmpty) parts.removeLast();
                      setDlgState(() => curPath = parts.join('/'));
                    },
                  ),
                Expanded(
                  child: FutureBuilder<List<dynamic>>(
                    future: widget.api.getFiles(_selectedDrive!, curPath),
                    builder: (_, snap) {
                      if (snap.hasError) {
                        return Center(child: Text('Error: ${snap.error}'));
                      }
                      if (!snap.hasData) {
                        return const Center(child: CircularProgressIndicator());
                      }
                      final dirs = snap.data!
                          .where((e) => e['type'] == 'folder')
                          .toList();
                      if (dirs.isEmpty) {
                        return const Center(child: Text('No subfolders'));
                      }
                      return ListView.builder(
                        itemCount: dirs.length,
                        itemBuilder: (_, idx) {
                          final d = dirs[idx] as Map<String, dynamic>;
                          return ListTile(
                            dense: true,
                            leading: const Icon(
                              Icons.folder,
                              color: Color(0xFFF59E0B),
                              size: 20,
                            ),
                            title: Text(d['name'] as String? ?? ''),
                            onTap: () => setDlgState(
                              () =>
                                  curPath = d['relative_path'] as String? ?? '',
                            ),
                          );
                        },
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () {
                _folderCtrl.text = curPath;
                unawaited(_saveDriveFolderPrefs());
                Navigator.pop(ctx);
              },
              child: const Text('Use This Folder'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _startDownload() async {
    final url = _urlCtrl.text.trim();
    if (url.isEmpty || _selectedDrive == null) return;
    setState(() => _starting = true);
    unawaited(_saveDriveFolderPrefs());
    try {
      await widget.api.startDownload(
        url: url,
        drive: _selectedDrive!,
        mode: _mode,
        downloadSubs: _downloadSubs,
        subfolder: _folderCtrl.text.trim(),
        ignoreArchive: _ignoreArchive,
      );
      _urlCtrl.clear();
      await _loadJobs();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e')));
      }
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final surface = Theme.of(context).colorScheme.surface;
    final mutedFg = AppColors.mutedFg(isDark);

    final activeJobs = _jobs.where((j) {
      final st = j['status'] as String? ?? '';
      return st == 'running' || st == 'queued';
    }).toList();
    final historyJobs = _jobs.where((j) {
      final st = j['status'] as String? ?? '';
      return st != 'running' && st != 'queued';
    }).toList();

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'YouTube / Music Downloader',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
        actions: [
          IconButton(
            icon: _cleaning
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.cleaning_services_outlined),
            tooltip: 'Cleanup Broken Downloads',
            onPressed: _cleaning ? null : _previewAndRunCleanup,
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh',
            onPressed: () {
              _loadStatus();
              _loadJobs();
            },
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 900),
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (_statusError != null)
                _errorBanner(_statusError!, _loadStatus),
              if (!_ytDlpOk || !_ffmpegOk)
                Container(
                  margin: const EdgeInsets.only(bottom: 14),
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: Colors.amber.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: Colors.amber.withValues(alpha: 0.4),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Missing PC Dependencies',
                        style: TextStyle(
                          color: Colors.amber,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 6),
                      if (!_ytDlpOk) _copyCmdRow(_wingetYtDlp),
                      if (!_ffmpegOk) _copyCmdRow(_wingetFfmpeg),
                    ],
                  ),
                ),
              TextField(
                controller: _urlCtrl,
                onChanged: (v) {
                  if (v.contains('music.youtube.com') &&
                      _mode != 'audio_only') {
                    setState(() => _mode = 'audio_only');
                  }
                },
                decoration: InputDecoration(
                  hintText: 'Paste YouTube / YT Music URL or playlist...',
                  filled: true,
                  fillColor: surface,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                  suffixIcon: IconButton(
                    icon: const Icon(
                      Icons.content_paste,
                      color: AppColors.accent,
                    ),
                    onPressed: () async {
                      final clip = await Clipboard.getData('text/plain');
                      if (clip?.text != null) {
                        _urlCtrl.text = clip!.text!;
                        if (clip.text!.contains('music.youtube.com')) {
                          setState(() => _mode = 'audio_only');
                        }
                      }
                    },
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: DropdownButtonFormField<String>(
                      initialValue: _selectedDrive,
                      dropdownColor: surface,
                      decoration: InputDecoration(
                        labelText: 'Drive',
                        filled: true,
                        fillColor: surface,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide.none,
                        ),
                      ),
                      items: _drives.map((d) {
                        return DropdownMenuItem<String>(
                          value: d['drive'] as String,
                          child: Text('${d['drive']} (${d['path']})'),
                        );
                      }).toList(),
                      onChanged: (v) {
                        setState(() => _selectedDrive = v);
                        unawaited(_saveDriveFolderPrefs());
                      },
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: TextField(
                      controller: _folderCtrl,
                      onChanged: (_) => unawaited(_saveDriveFolderPrefs()),
                      decoration: InputDecoration(
                        labelText: 'Download Path (opt)',
                        filled: true,
                        fillColor: surface,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide.none,
                        ),
                        suffixIcon: IconButton(
                          icon: const Icon(
                            Icons.folder_open,
                            color: AppColors.accent,
                            size: 20,
                          ),
                          tooltip: 'Browse folder',
                          onPressed: _pickDownloadFolder,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              SegmentedButton<String>(
                segments: const [
                  ButtonSegment(value: 'mixed', label: Text('Mixed')),
                  ButtonSegment(value: 'audio_only', label: Text('Audio')),
                  ButtonSegment(
                    value: 'video_only',
                    label: Text('Video 1080p'),
                  ),
                ],
                selected: {_mode},
                onSelectionChanged: (s) => setState(() => _mode = s.first),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text(
                  'English Subtitles / Lyrics (.srt)',
                  style: TextStyle(fontSize: 14),
                ),
                value: _downloadSubs,
                onChanged: (v) => setState(() => _downloadSubs = v),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text(
                  'Ignore YouTube archive',
                  style: TextStyle(fontSize: 14),
                ),
                subtitle: const Text(
                  'Tracks already in your library are still skipped',
                  style: TextStyle(fontSize: 12),
                ),
                value: _ignoreArchive,
                onChanged: (v) => setState(() => _ignoreArchive = v),
              ),
              SizedBox(
                height: 46,
                child: FilledButton.icon(
                  onPressed: _starting ? null : _startDownload,
                  icon: const Icon(Icons.download),
                  label: Text(_starting ? 'Starting...' : 'Start Download'),
                ),
              ),
              const SizedBox(height: 20),
              if (_jobsError != null) _errorBanner(_jobsError!, _loadJobs),
              if (activeJobs.isNotEmpty) ...[
                Text(
                  'Active (${activeJobs.length})',
                  style: TextStyle(
                    color: mutedFg,
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 8),
                ...activeJobs.map(
                  (j) => _buildJobCard(j, surface, mutedFg, isDark),
                ),
                const SizedBox(height: 14),
              ],
              Text(
                'History (${historyJobs.length})',
                style: TextStyle(
                  color: mutedFg,
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 8),
              if (_jobs.isEmpty && _jobsError == null)
                Padding(
                  padding: const EdgeInsets.all(24),
                  child: Center(
                    child: Text(
                      'No downloads yet',
                      style: TextStyle(color: mutedFg),
                    ),
                  ),
                )
              else if (historyJobs.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Center(
                    child: Text(
                      'No completed or past downloads',
                      style: TextStyle(color: mutedFg),
                    ),
                  ),
                )
              else
                ...historyJobs.map(
                  (j) => _buildJobCard(j, surface, mutedFg, isDark),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _errorBanner(String msg, VoidCallback onRetry) {
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.redAccent.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.redAccent.withValues(alpha: 0.4)),
      ),
      child: Row(
        children: [
          const Icon(Icons.error_outline, color: Colors.redAccent, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              msg,
              style: const TextStyle(color: Colors.redAccent, fontSize: 12),
            ),
          ),
          TextButton(onPressed: onRetry, child: const Text('Retry')),
        ],
      ),
    );
  }

  Widget _buildJobCard(
    Map<String, dynamic> job,
    Color surface,
    Color mutedFg,
    bool isDark,
  ) {
    final pct = ((job['progress_percent'] as num?) ?? 0).toDouble();
    final status = job['status'] as String? ?? '';
    final isActive = status == 'running' || status == 'queued';
    final logs = (job['log_tail'] as List<dynamic>? ?? []).cast<String>();
    final failedItems = (job['failed_items'] as List<dynamic>? ?? [])
        .cast<String>();
    final failedCount =
        (job['failed_count'] as num?)?.toInt() ?? failedItems.length;
    final outputFolder = (job['output_folder'] as String?) ?? '';
    final failCategory = job['failure_category'] as String?;
    final alreadyOnServer =
        (job['already_on_server'] as num?)?.toInt() ??
        (job['skipped_count'] as num?)?.toInt() ??
        0;
    final doneCount = (job['downloaded_count'] as num?)?.toInt() ?? 0;
    final playlistId = job['playlist_id'];
    final canRetry =
        !isActive &&
        (failedCount > 0 ||
            status == 'failed' ||
            status == 'interrupted' ||
            status == 'completed_with_errors');

    return Card(
      color: surface,
      margin: const EdgeInsets.only(bottom: 10),
      child: ExpansionTile(
        title: Text(
          job['current_item'] as String? ?? job['url'] as String,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 4),
            Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  '$alreadyOnServer already on server · $doneCount downloaded · $failedCount failed${playlistId != null ? ' · Playlist synced' : ''}',
                  style: TextStyle(color: mutedFg, fontSize: 12),
                ),
                if (failCategory != null && failCategory.isNotEmpty)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.redAccent.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      failCategory,
                      style: const TextStyle(
                        color: Colors.redAccent,
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            LinearProgressIndicator(value: (pct / 100).clamp(0.0, 1.0)),
            if (failedCount > 0 ||
                failedItems.isNotEmpty ||
                outputFolder.isNotEmpty ||
                canRetry ||
                playlistId != null) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  if (canRetry)
                    InkWell(
                      onTap: () async {
                        try {
                          await widget.api.retryDownloadJob(
                            job['job_id'] as String,
                          );
                          await _loadJobs();
                        } catch (e) {
                          if (mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text('Retry error: $e')),
                            );
                          }
                        }
                      },
                      borderRadius: BorderRadius.circular(8),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: AppColors.accent.withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: AppColors.accent.withValues(alpha: 0.45),
                          ),
                        ),
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.refresh,
                              color: AppColors.accent,
                              size: 14,
                            ),
                            SizedBox(width: 5),
                            Text(
                              'Retry Failed',
                              style: TextStyle(
                                color: AppColors.accent,
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (playlistId != null && widget.onOpenMusic != null)
                    InkWell(
                      onTap: () {
                        Navigator.pop(context);
                        widget.onOpenMusic?.call();
                      },
                      borderRadius: BorderRadius.circular(8),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: AppColors.green.withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: AppColors.green.withValues(alpha: 0.45),
                          ),
                        ),
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.queue_music,
                              color: AppColors.green,
                              size: 14,
                            ),
                            SizedBox(width: 5),
                            Text(
                              'Open Playlist',
                              style: TextStyle(
                                color: AppColors.green,
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (failedCount > 0 || failedItems.isNotEmpty)
                    InkWell(
                      onTap: () => _showFailedSheet(
                        failedItems,
                        failedCount,
                        outputFolder,
                      ),
                      borderRadius: BorderRadius.circular(8),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.redAccent.withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: Colors.redAccent.withValues(alpha: 0.45),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.error_outline,
                              color: Colors.redAccent,
                              size: 14,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              'View Failed (${failedItems.isNotEmpty ? failedItems.length : failedCount})',
                              style: const TextStyle(
                                color: Colors.redAccent,
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (outputFolder.isNotEmpty)
                    InkWell(
                      onTap: () {
                        Clipboard.setData(ClipboardData(text: outputFolder));
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text('Folder: $outputFolder (copied)'),
                          ),
                        );
                      },
                      borderRadius: BorderRadius.circular(8),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: AppColors.mutedBg(isDark),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.folder_outlined,
                              size: 14,
                              color: AppColors.accent,
                            ),
                            SizedBox(width: 5),
                            Text(
                              'Folder Path',
                              style: TextStyle(
                                fontSize: 12,
                                color: AppColors.accent,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ],
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (isActive)
              IconButton(
                icon: const Icon(Icons.cancel, color: Colors.redAccent),
                onPressed: () async {
                  await widget.api.cancelDownloadJob(job['job_id'] as String);
                  _loadJobs();
                },
              ),
            Icon(Icons.expand_more, color: mutedFg),
          ],
        ),
        children: [
          if (failedItems.isNotEmpty)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              color: Colors.red.withValues(alpha: 0.14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Failed (${failedItems.length}):',
                    style: const TextStyle(
                      color: Colors.redAccent,
                      fontWeight: FontWeight.w700,
                      fontSize: 12,
                    ),
                  ),
                  const SizedBox(height: 4),
                  ...failedItems.map(
                    (fi) => Text('• $fi', style: const TextStyle(fontSize: 11)),
                  ),
                ],
              ),
            ),
          if (logs.isNotEmpty)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              color: AppColors.mutedBg(isDark),
              child: Text(
                logs.join('\n'),
                style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
              ),
            ),
        ],
      ),
    );
  }

  void _showFailedSheet(
    List<String> failedItems,
    int failedCount,
    String outputFolder,
  ) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: SizedBox(
            height: MediaQuery.of(ctx).size.height * 0.65,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 12, 8),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.error_outline,
                        color: Colors.redAccent,
                        size: 20,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Failed Tracks (${failedItems.isNotEmpty ? failedItems.length : failedCount})',
                          style: const TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      if (failedItems.isNotEmpty)
                        TextButton.icon(
                          onPressed: () {
                            Clipboard.setData(
                              ClipboardData(text: failedItems.join('\n')),
                            );
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text('Copied failed list'),
                              ),
                            );
                          },
                          icon: const Icon(Icons.copy, size: 16),
                          label: const Text('Copy'),
                        ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: failedItems.isEmpty
                      ? Padding(
                          padding: const EdgeInsets.all(16),
                          child: Text(
                            'Per-track failure details are not in this job\'s response yet. Check failed_log.txt in:\n$outputFolder',
                            style: const TextStyle(fontSize: 13),
                          ),
                        )
                      : ListView.separated(
                          padding: const EdgeInsets.all(16),
                          itemCount: failedItems.length,
                          separatorBuilder: (_, _) => const Divider(height: 16),
                          itemBuilder: (_, i) => SelectableText(
                            '${i + 1}. ${failedItems[i]}',
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _copyCmdRow(String cmd) {
    return Row(
      children: [
        Expanded(
          child: Text(
            cmd,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
          ),
        ),
        IconButton(
          icon: const Icon(Icons.copy, size: 16),
          onPressed: () {
            Clipboard.setData(ClipboardData(text: cmd));
            ScaffoldMessenger.of(context)
                .showSnackBar(SnackBar(content: Text('Copied: $cmd')));
          },
        ),
      ],
    );
  }
}
