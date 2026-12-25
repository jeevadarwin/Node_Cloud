import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/api_client.dart';
import '../services/notification_service.dart';

class DownloaderScreen extends StatefulWidget {
  final CloudApiClient api;

  const DownloaderScreen({super.key, required this.api});

  @override
  State<DownloaderScreen> createState() => _DownloaderScreenState();
}

class _DownloaderScreenState extends State<DownloaderScreen> {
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

  List<Map<String, dynamic>> _jobs = [];
  final Set<String> _notifiedDone = {};
  Timer? _pollTimer;

  @override
  void initState() {
    super.initState();
    _loadStatus();
    _loadJobs();
    _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (_jobs.any((j) => j['status'] == 'running')) {
        _loadJobs();
      }
    });
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _urlCtrl.dispose();
    _folderCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadStatus() async {
    try {
      final st = await widget.api.getDownloaderStatus();
      if (!mounted) return;
      final drives = (st['drives'] as List<dynamic>? ?? [])
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      setState(() {
        _ytDlpOk = st['yt_dlp_available'] == true;
        _ffmpegOk = st['ffmpeg_available'] == true;
        _wingetYtDlp = (st['winget_yt_dlp'] as String?) ?? _wingetYtDlp;
        _wingetFfmpeg = (st['winget_ffmpeg'] as String?) ?? _wingetFfmpeg;
        _drives = drives;
        if (_selectedDrive == null && drives.isNotEmpty) {
          final avail = drives.firstWhere((d) => d['available'] == true, orElse: () => drives.first);
          _selectedDrive = avail['drive'] as String?;
        }
      });
    } catch (_) {}
  }

  Future<void> _loadJobs() async {
    try {
      final raw = await widget.api.getDownloadJobs();
      if (!mounted) return;
      final list = raw.map((e) => Map<String, dynamic>.from(e as Map)).toList();
      setState(() => _jobs = list);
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
        } else if ((status == 'completed' || status == 'error') && !_notifiedDone.contains(jid)) {
          _notifiedDone.add(jid);
          NotificationService.showDownloadDone(
            id: notifId,
            title: status == 'completed' ? 'Download Complete' : 'Download Failed',
            body: '${j['downloaded_count'] ?? 0} downloaded • ${j['output_folder'] ?? ''}',
          );
        }
      }
    } catch (_) {}
  }

  Future<void> _pickDownloadFolder() async {
    if (_selectedDrive == null) return;
    String curPath = _folderCtrl.text.trim();
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlgState) => AlertDialog(
          backgroundColor: const Color(0xFF141417),
          title: Text('Select Path (${_selectedDrive!})', style: const TextStyle(color: Colors.white, fontSize: 16)),
          content: SizedBox(
            width: double.maxFinite,
            height: 300,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  curPath.isEmpty ? '/ (Drive Root)' : '/$curPath',
                  style: const TextStyle(color: Color(0xFF38BDF8), fontSize: 12),
                ),
                const SizedBox(height: 8),
                if (curPath.isNotEmpty)
                  ListTile(
                    dense: true,
                    leading: const Icon(Icons.arrow_upward, color: Colors.white70, size: 18),
                    title: const Text('.. (Up)', style: TextStyle(color: Colors.white70)),
                    onTap: () {
                      final parts = curPath.split('/').where((p) => p.isNotEmpty).toList();
                      if (parts.isNotEmpty) parts.removeLast();
                      setDlgState(() => curPath = parts.join('/'));
                    },
                  ),
                Expanded(
                  child: FutureBuilder<List<dynamic>>(
                    future: widget.api.getFiles(_selectedDrive!, curPath),
                    builder: (_, snap) {
                      if (!snap.hasData) return const Center(child: CircularProgressIndicator());
                      final dirs = snap.data!.where((e) => e['type'] == 'folder').toList();
                      if (dirs.isEmpty) {
                        return const Center(child: Text('No subfolders', style: TextStyle(color: Colors.white54)));
                      }
                      return ListView.builder(
                        itemCount: dirs.length,
                        itemBuilder: (_, idx) {
                          final d = dirs[idx] as Map<String, dynamic>;
                          return ListTile(
                            dense: true,
                            leading: const Icon(Icons.folder, color: Color(0xFFF59E0B), size: 20),
                            title: Text(d['name'] as String? ?? '', style: const TextStyle(color: Colors.white)),
                            onTap: () => setDlgState(() => curPath = d['relative_path'] as String? ?? ''),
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
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            FilledButton(
              onPressed: () {
                _folderCtrl.text = curPath;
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
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
      }
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF09090B),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        foregroundColor: Colors.white,
        title: const Text('YouTube / Music Downloader', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 900),
          child: ListView(
            padding: const EdgeInsets.all(16),
        children: [
          if (!_ytDlpOk || !_ffmpegOk)
            Container(
              margin: const EdgeInsets.only(bottom: 14),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: Colors.amber.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: Colors.amber.withValues(alpha: 0.4)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Missing PC Dependencies', style: TextStyle(color: Colors.amber, fontWeight: FontWeight.w700)),
                  const SizedBox(height: 6),
                  if (!_ytDlpOk)
                    _copyCmdRow(_wingetYtDlp),
                  if (!_ffmpegOk)
                    _copyCmdRow(_wingetFfmpeg),
                ],
              ),
            ),
          TextField(
            controller: _urlCtrl,
            style: const TextStyle(color: Colors.white),
            onChanged: (v) {
              if (v.contains('music.youtube.com') && _mode != 'audio_only') {
                setState(() => _mode = 'audio_only');
              }
            },
            decoration: InputDecoration(
              hintText: 'Paste YouTube / YT Music URL or playlist...',
              hintStyle: const TextStyle(color: Colors.white54),
              filled: true,
              fillColor: const Color(0xFF141417),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
              suffixIcon: IconButton(
                icon: const Icon(Icons.content_paste, color: Color(0xFF38BDF8)),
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
                  dropdownColor: const Color(0xFF141417),
                  style: const TextStyle(color: Colors.white),
                  decoration: InputDecoration(
                    labelText: 'Drive',
                    labelStyle: const TextStyle(color: Colors.white60),
                    filled: true,
                    fillColor: const Color(0xFF141417),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
                  ),
                  items: _drives.map((d) {
                    return DropdownMenuItem<String>(
                      value: d['drive'] as String,
                      child: Text('${d['drive']} (${d['path']})'),
                    );
                  }).toList(),
                  onChanged: (v) => setState(() => _selectedDrive = v),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: TextField(
                  controller: _folderCtrl,
                  style: const TextStyle(color: Colors.white),
                  decoration: InputDecoration(
                    labelText: 'Download Path (opt)',
                    labelStyle: const TextStyle(color: Colors.white60),
                    filled: true,
                    fillColor: const Color(0xFF141417),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
                    suffixIcon: IconButton(
                      icon: const Icon(Icons.folder_open, color: Color(0xFF38BDF8), size: 20),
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
              ButtonSegment(value: 'video_only', label: Text('Video 1080p')),
            ],
            selected: {_mode},
            onSelectionChanged: (s) => setState(() => _mode = s.first),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('English Subtitles / Lyrics (.srt)', style: TextStyle(color: Colors.white, fontSize: 14)),
            value: _downloadSubs,
            onChanged: (v) => setState(() => _downloadSubs = v),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Force Re-download (ignore archive)', style: TextStyle(color: Colors.white, fontSize: 14)),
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
          const Text('Download Queue', style: TextStyle(color: Colors.white70, fontSize: 13, fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          if (_jobs.isEmpty)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Center(child: Text('No downloads yet', style: TextStyle(color: Colors.white38))),
            )
          else
            ..._jobs.map((job) {
              final pct = ((job['progress_percent'] as num?) ?? 0).toDouble();
              final isRunning = job['status'] == 'running';
              final logs = (job['log_tail'] as List<dynamic>? ?? []).cast<String>();
              final failedItems = (job['failed_items'] as List<dynamic>? ?? []).cast<String>();
              final failedCount = (job['failed_count'] as num?)?.toInt() ?? failedItems.length;
              final outputFolder = (job['output_folder'] as String?) ?? '';
              return Card(
                color: const Color(0xFF141417),
                margin: const EdgeInsets.only(bottom: 10),
                child: ExpansionTile(
                  title: Text(
                    job['current_item'] as String? ?? job['url'] as String,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600),
                  ),
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SizedBox(height: 4),
                      Text(
                        '${job['status']} • ${job['downloaded_count']} done • ${job['skipped_count'] ?? 0} skipped • $failedCount failed',
                        style: const TextStyle(color: Colors.white60, fontSize: 12),
                      ),
                      const SizedBox(height: 6),
                      LinearProgressIndicator(value: (pct / 100).clamp(0.0, 1.0)),
                      if (failedCount > 0 || failedItems.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        InkWell(
                          onTap: () => _showFailedSheet(failedItems, failedCount, outputFolder),
                          borderRadius: BorderRadius.circular(8),
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                            decoration: BoxDecoration(
                              color: Colors.redAccent.withValues(alpha: 0.16),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: Colors.redAccent.withValues(alpha: 0.45)),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.error_outline, color: Colors.redAccent, size: 14),
                                const SizedBox(width: 6),
                                Text(
                                  'View Failed (${failedItems.isNotEmpty ? failedItems.length : failedCount})',
                                  style: const TextStyle(color: Colors.redAccent, fontSize: 12, fontWeight: FontWeight.w700),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (isRunning)
                        IconButton(
                          icon: const Icon(Icons.cancel, color: Colors.redAccent),
                          onPressed: () async {
                            await widget.api.cancelDownloadJob(job['job_id'] as String);
                            _loadJobs();
                          },
                        ),
                      const Icon(Icons.expand_more, color: Colors.white54),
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
                            Text('Failed (${failedItems.length}):', style: const TextStyle(color: Colors.redAccent, fontWeight: FontWeight.w700, fontSize: 12)),
                            const SizedBox(height: 4),
                            ...failedItems.map((fi) => Text('• $fi', style: const TextStyle(color: Colors.white70, fontSize: 11))),
                          ],
                        ),
                      ),
                    if (logs.isNotEmpty)
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        color: Colors.black54,
                        child: Text(
                          logs.join('\n'),
                          style: const TextStyle(fontFamily: 'monospace', fontSize: 11, color: Colors.white70),
                        ),
                      ),
                  ],
                ),
              );
            }),
        ],
      ),
      ),
      ),
    );
  }

  void _showFailedSheet(List<String> failedItems, int failedCount, String outputFolder) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF141417),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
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
                      const Icon(Icons.error_outline, color: Colors.redAccent, size: 20),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Failed Tracks (${failedItems.isNotEmpty ? failedItems.length : failedCount})',
                          style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w700),
                        ),
                      ),
                      if (failedItems.isNotEmpty)
                        TextButton.icon(
                          onPressed: () {
                            Clipboard.setData(ClipboardData(text: failedItems.join('\n')));
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('Copied failed list')),
                            );
                          },
                          icon: const Icon(Icons.copy, size: 16),
                          label: const Text('Copy'),
                        ),
                    ],
                  ),
                ),
                const Divider(height: 1, color: Colors.white12),
                Expanded(
                  child: failedItems.isEmpty
                      ? Padding(
                          padding: const EdgeInsets.all(16),
                          child: Text(
                            'Per-track failure details are not in this job\'s response yet. Restart LocalMediaServer on your PC for new jobs, or check failed_log.txt in:\n$outputFolder',
                            style: const TextStyle(color: Colors.white70, fontSize: 13),
                          ),
                        )
                      : ListView.separated(
                          padding: const EdgeInsets.all(16),
                          itemCount: failedItems.length,
                          separatorBuilder: (_, _) => const Divider(height: 16, color: Colors.white10),
                          itemBuilder: (_, i) => SelectableText(
                            '${i + 1}. ${failedItems[i]}',
                            style: const TextStyle(color: Colors.white70, fontSize: 12),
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
        Expanded(child: Text(cmd, style: const TextStyle(fontFamily: 'monospace', fontSize: 12, color: Colors.white))),
        IconButton(
          icon: const Icon(Icons.copy, size: 16, color: Colors.white70),
          onPressed: () {
            Clipboard.setData(ClipboardData(text: cmd));
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Copied: $cmd')));
          },
        ),
      ],
    );
  }
}
