import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/app_theme.dart';
import '../services/api_client.dart';
import '../services/audio_controller.dart';
import '../services/offline_music_service.dart';
import '../widgets/auth_network_image.dart';
import '../widgets/dialogs.dart';
import '../widgets/skeleton_loaders.dart';
import 'duplicates_screen.dart';
import 'listening_reports_screen.dart';

class MusicScreen extends StatefulWidget {
  final CloudApiClient api;
  final AudioController audio;
  final OfflineMusicService? offlineMusic;
  final Map<String, dynamic> musicHome;
  final List<dynamic> musicLibrary;
  final List<dynamic> playlists;
  final bool appLoading;
  final Color mutedBg;
  final Color mutedFg;
  final VoidCallback onBack;
  final Future<void> Function(String range) onLoadMusicHome;
  final Future<void> Function(String query) onLoadMusicLibrary;
  final Future<void> Function() onLoadPlaylists;
  final Future<void> Function(String range, String query) onRefreshMusic;
  final ValueChanged<String> onShowSnack;

  const MusicScreen({
    super.key,
    required this.api,
    required this.audio,
    this.offlineMusic,
    required this.musicHome,
    required this.musicLibrary,
    required this.playlists,
    required this.appLoading,
    required this.mutedBg,
    required this.mutedFg,
    required this.onBack,
    required this.onLoadMusicHome,
    required this.onLoadMusicLibrary,
    required this.onLoadPlaylists,
    required this.onRefreshMusic,
    required this.onShowSnack,
  });

  @override
  State<MusicScreen> createState() => _MusicScreenState();
}

class _MusicScreenState extends State<MusicScreen> {
  String _ytmSub = 'home'; // home | library | playlists
  String _ytmRange = '7d';
  String _musicQuery = '';
  String _librarySort = 'title';
  String _playlistSort = 'default';
  Map<String, dynamic>? _activePlaylist;
  bool _selectingPlaylists = false;
  final Set<int> _selectedPlaylistIds = {};
  bool _selectingPlaylistTracks = false;
  final Set<int> _selectedPlaylistTrackIds = {};
  bool _selectingLibraryTracks = false;
  final Set<int> _selectedLibraryTrackIds = {};
  bool _findingInPlaylist = false;
  String _playlistSearchQuery = '';
  Map<String, dynamic>? _remoteSession;
  bool _dismissedRemoteBanner = false;
  List<dynamic> _smartPlaylists = [];
  String _libFilter =
      'tracks'; // tracks | favorites | albums | artists | genres | offline
  List<dynamic> _favorites = [];
  List<dynamic> _albums = [];
  List<dynamic> _artists = [];
  List<dynamic> _genres = [];
  bool _loadingLibGroup = false;

  @override
  void initState() {
    super.initState();
    _loadRemoteSession();
    _loadSmartPlaylists();
    widget.offlineMusic?.addListener(_onOfflineChanged);
  }

  Future<void> _loadSmartPlaylists() async {
    try {
      final list = await widget.api.getSmartPlaylists();
      if (mounted) setState(() => _smartPlaylists = list);
    } catch (_) {}
  }

  Future<void> _loadLibGroup(String filter) async {
    setState(() {
      _libFilter = filter;
      _loadingLibGroup = filter != 'tracks' && filter != 'offline';
    });
    try {
      if (filter == 'favorites') {
        final res = await widget.api.getFavoriteTracks();
        if (mounted) setState(() => _favorites = res);
      } else if (filter == 'albums') {
        final res = await widget.api.getMusicAlbums();
        if (mounted) setState(() => _albums = res);
      } else if (filter == 'artists') {
        final res = await widget.api.getMusicArtists();
        if (mounted) setState(() => _artists = res);
      } else if (filter == 'genres') {
        final res = await widget.api.getMusicGenres();
        if (mounted) setState(() => _genres = res);
      }
    } catch (_) {}
    if (mounted) setState(() => _loadingLibGroup = false);
  }

  @override
  void dispose() {
    widget.offlineMusic?.removeListener(_onOfflineChanged);
    super.dispose();
  }

  void _onOfflineChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _loadRemoteSession() async {
    final res = await widget.api.getPlaybackState();
    if (!mounted || res == null) return;
    final session = res['session'] as Map<String, dynamic>?;
    if (session != null &&
        session['is_other_device'] == true &&
        session['track'] != null) {
      setState(() => _remoteSession = session);
    }
  }

  @override
  Widget build(BuildContext context) {
    final stats = (widget.musicHome['stats'] as Map<String, dynamic>?) ?? {};
    final quickPicks =
        (widget.musicHome['quick_picks'] as List<dynamic>?) ?? [];
    final onRepeat = (widget.musicHome['on_repeat'] as List<dynamic>?) ?? [];

    return Column(
      key: const ValueKey('music'),
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 6),
          child: Row(
            children: [
              IconButton(
                icon: const Icon(Icons.arrow_back, size: 20),
                onPressed: widget.onBack,
              ),
              _ytmChip('Home', 'home'),
              const SizedBox(width: 6),
              _ytmChip('Library', 'library'),
              const SizedBox(width: 6),
              _ytmChip('Playlists', 'playlists'),
              if (widget.offlineMusic != null) ...[
                const SizedBox(width: 6),
                _ytmChip('Offline', 'offline'),
              ],
              const SizedBox(width: 6),
              IconButton(
                icon: const Icon(Icons.refresh, size: 20),
                tooltip: 'Refresh Music',
                onPressed: () => widget.onRefreshMusic(_ytmRange, _musicQuery),
              ),
              if (!widget.api.isReadOnly)
                IconButton(
                  icon: const Icon(Icons.auto_fix_high_outlined, size: 20),
                  tooltip: 'Exact-Hash Duplicates',
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => DuplicatesScreen(
                          api: widget.api,
                          onChanged: () =>
                              widget.onRefreshMusic(_ytmRange, _musicQuery),
                        ),
                      ),
                    );
                  },
                ),
            ],
          ),
        ),
        Expanded(
          child: widget.appLoading
              ? const MusicLibrarySkeleton()
              : _ytmSub == 'home'
              ? ListView(
                  padding: const EdgeInsets.fromLTRB(18, 6, 18, 24),
                  children: [
                    if (_remoteSession != null && !_dismissedRemoteBanner)
                      _buildRemoteResumeBanner(_remoteSession!),
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(20),
                        gradient: LinearGradient(
                          colors: [
                            const Color(0xFF38BDF8).withValues(alpha: 0.16),
                            const Color(0xFFD71921).withValues(alpha: 0.14),
                            widget.mutedBg,
                          ],
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              const Text(
                                'LISTENING RECAP',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    stats['top_artist'] != null
                                        ? 'Top: ${stats['top_artist']['artist']}'
                                        : '—',
                                    style: const TextStyle(
                                      fontSize: 12,
                                      color: Color(0xFF38BDF8),
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  InkWell(
                                    borderRadius: BorderRadius.circular(12),
                                    onTap: () {
                                      Navigator.of(context).push(
                                        MaterialPageRoute(
                                          builder: (_) =>
                                              ListeningReportsScreen(
                                                api: widget.api,
                                              ),
                                        ),
                                      );
                                    },
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 3,
                                      ),
                                      decoration: BoxDecoration(
                                        color: Colors.white12,
                                        borderRadius: BorderRadius.circular(12),
                                      ),
                                      child: const Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            Icons.bar_chart_rounded,
                                            size: 14,
                                          ),
                                          SizedBox(width: 4),
                                          Text(
                                            'Reports',
                                            style: TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              _recapStat(
                                AppFormatters.fmtSec(
                                  stats['today_seconds'] as int?,
                                ),
                                'Today',
                              ),
                              _recapStat(
                                AppFormatters.fmtSec(
                                  stats['week_seconds'] as int?,
                                ),
                                '7 Days',
                              ),
                              _recapStat(
                                AppFormatters.fmtSec(
                                  stats['all_time_seconds'] as int?,
                                ),
                                'All Time',
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'Speed dial',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: widget.mutedFg,
                      ),
                    ),
                    const SizedBox(height: 10),
                    GridView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      itemCount: quickPicks.length,
                      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: MediaQuery.sizeOf(context).width >= 900
                            ? 6
                            : 3,
                        mainAxisSpacing: 8,
                        crossAxisSpacing: 8,
                      ),
                      itemBuilder: (_, idx) {
                        final t = quickPicks[idx] as Map<String, dynamic>;
                        return GestureDetector(
                          onTap: () =>
                              widget.audio.playFromQueue(t, quickPicks),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(14),
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                AuthNetworkImage(
                                  url: widget.api.musicCoverUrl(t['id'] as int),
                                  api: widget.api,
                                  fit: BoxFit.cover,
                                  errorWidget: (_, _, _) => Container(
                                    color: widget.mutedBg,
                                    child: const Icon(
                                      Icons.music_note,
                                      color: Colors.white38,
                                    ),
                                  ),
                                ),
                                Positioned(
                                  left: 0,
                                  right: 0,
                                  bottom: 0,
                                  child: Container(
                                    padding: const EdgeInsets.all(6),
                                    color: Colors.black54,
                                    child: Text(
                                      t['title'] as String,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                    const SizedBox(height: 18),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          'Songs on repeat',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: widget.mutedFg,
                          ),
                        ),
                        Row(
                          children: ['7d', '30d', 'all'].map((r) {
                            return Padding(
                              padding: const EdgeInsets.only(left: 4),
                              child: ChoiceChip(
                                label: Text(r),
                                selected: _ytmRange == r,
                                onSelected: (_) {
                                  setState(() => _ytmRange = r);
                                  widget.onLoadMusicHome(r);
                                },
                              ),
                            );
                          }).toList(),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      height: 180,
                      child: onRepeat.isEmpty
                          ? Center(
                              child: Text(
                                'Play songs to build Repeat stats',
                                style: TextStyle(color: widget.mutedFg),
                              ),
                            )
                          : ListView.builder(
                              scrollDirection: Axis.horizontal,
                              itemCount: onRepeat.length,
                              itemBuilder: (_, idx) {
                                final t = onRepeat[idx] as Map<String, dynamic>;
                                return GestureDetector(
                                  onTap: () =>
                                      widget.audio.playFromQueue(t, onRepeat),
                                  child: Container(
                                    width: 130,
                                    margin: const EdgeInsets.only(right: 10),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        ClipRRect(
                                          borderRadius: BorderRadius.circular(
                                            14,
                                          ),
                                          child: AuthNetworkImage(
                                            url: widget.api.musicCoverUrl(
                                              t['id'] as int,
                                            ),
                                            api: widget.api,
                                            width: 130,
                                            height: 130,
                                            fit: BoxFit.cover,
                                            errorWidget: (_, _, _) => Container(
                                              width: 130,
                                              height: 130,
                                              color: widget.mutedBg,
                                              child: const Icon(
                                                Icons.music_note,
                                                color: Colors.white38,
                                              ),
                                            ),
                                          ),
                                        ),
                                        const SizedBox(height: 6),
                                        Text(
                                          t['title'] as String,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontWeight: FontWeight.w600,
                                            fontSize: 13,
                                          ),
                                        ),
                                        Text(
                                          '${t['plays']} plays',
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: widget.mutedFg,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                    ),
                    if (_smartPlaylists.isNotEmpty) ...[
                      const SizedBox(height: 18),
                      const Text(
                        'Smart Playlists',
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 10),
                      SizedBox(
                        height: 118,
                        child: ListView.builder(
                          scrollDirection: Axis.horizontal,
                          itemCount: _smartPlaylists.length,
                          itemBuilder: (_, idx) {
                            final sp =
                                _smartPlaylists[idx] as Map<String, dynamic>;
                            final covId = sp['cover_track_id'] as int?;
                            return GestureDetector(
                              onTap: () => _openSmartPlaylist(
                                sp['slug'] as String,
                                sp['name'] as String,
                              ),
                              child: Container(
                                width: 150,
                                margin: const EdgeInsets.only(right: 10),
                                padding: const EdgeInsets.all(12),
                                decoration: BoxDecoration(
                                  color: widget.mutedBg,
                                  borderRadius: BorderRadius.circular(16),
                                  border: Border.all(color: Colors.white10),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Icon(
                                          covId != null
                                              ? Icons.auto_awesome
                                              : Icons.queue_music,
                                          size: 18,
                                          color: const Color(0xFF38BDF8),
                                        ),
                                        const Spacer(),
                                        Text(
                                          '${sp['track_count'] ?? 0}',
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: widget.mutedFg,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ],
                                    ),
                                    const Spacer(),
                                    Text(
                                      sp['name'] as String? ?? '',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w700,
                                        fontSize: 13,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      sp['description'] as String? ?? '',
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 10,
                                        color: widget.mutedFg,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ],
                  ],
                )
              : _ytmSub == 'library'
              ? _buildMusicLibraryView()
              : _ytmSub == 'offline'
              ? _buildOfflineView()
              : (_activePlaylist != null
                    ? _buildPlaylistDetailView(_activePlaylist!)
                    : _buildPlaylistsListView()),
        ),
      ],
    );
  }

  Widget _buildYtmTrackRow(
    Map<String, dynamic> t,
    List<dynamic> queueList, {
    int? playlistId,
    bool selecting = false,
    Set<int>? selectedIds,
    VoidCallback? onToggleSelect,
  }) {
    final tid = t['id'] as int;
    final available = t['available'] != false;
    final isOffline = widget.offlineMusic?.isTrackOffline(tid) ?? false;
    final isPlayable = available || isOffline;
    final isCurrent = widget.audio.currentTrack?['id'] == tid;
    final isSelected = selectedIds?.contains(tid) ?? false;
    final dur = AppFormatters.fmtTrackDur(t['duration']);
    final unavailReason = t['unavailable_reason'] == 'drive_offline'
        ? 'Drive offline'
        : 'File missing';
    return Opacity(
      opacity: isPlayable ? 1.0 : 0.45,
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 2),
        selected: isSelected,
        selectedTileColor: const Color(0xFF38BDF8).withValues(alpha: 0.14),
        leading: Stack(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: AuthNetworkImage(
                url: widget.api.musicCoverUrl(tid),
                api: widget.api,
                width: 48,
                height: 48,
                fit: BoxFit.cover,
                errorWidget: (_, _, _) => Container(
                  width: 48,
                  height: 48,
                  color: widget.mutedBg,
                  child: const Icon(Icons.music_note, color: Colors.white38),
                ),
              ),
            ),
            if (selecting)
              Positioned(
                right: 2,
                top: 2,
                child: Icon(
                  isSelected
                      ? Icons.check_circle
                      : Icons.radio_button_unchecked,
                  size: 18,
                  color: isSelected ? const Color(0xFF38BDF8) : Colors.white,
                ),
              ),
          ],
        ),
        title: Row(
          children: [
            Expanded(
              child: Text(
                t['title'] as String? ?? '',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 14,
                  color: isCurrent ? const Color(0xFF38BDF8) : null,
                ),
              ),
            ),
            if (isOffline)
              const Padding(
                padding: EdgeInsets.only(left: 6),
                child: Icon(
                  Icons.download_done_rounded,
                  size: 14,
                  color: Color(0xFF10B981),
                ),
              ),
          ],
        ),
        subtitle: Text(
          isPlayable
              ? '${t['artist'] ?? 'Unknown'} • ${t['album'] ?? 'Local'}'
              : 'Unavailable ($unavailReason) • ${t['artist'] ?? 'Unknown'}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 12,
            color: isPlayable ? widget.mutedFg : Colors.orangeAccent,
          ),
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (t['is_favorite'] == true)
              const Padding(
                padding: EdgeInsets.only(right: 4),
                child: Icon(Icons.favorite, size: 14, color: Colors.pinkAccent),
              ),
            if (dur.isNotEmpty)
              Text(
                dur,
                style: TextStyle(
                  fontSize: 12,
                  color: widget.mutedFg,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            PopupMenuButton<String>(
              icon: Icon(Icons.more_vert, size: 18, color: widget.mutedFg),
              onSelected: (v) async {
                if (v == 'toggle_fav') {
                  final fav = await widget.api.toggleTrackFavorite(tid);
                  t['is_favorite'] = fav;
                  if (mounted) {
                    setState(() {
                      if (!fav) {
                        _favorites.removeWhere((e) => e['id'] == tid);
                      }
                    });
                  }
                  widget.onShowSnack(
                    fav ? 'Added to Favorites' : 'Removed from Favorites',
                  );
                } else if (v == 'play_next') {
                  widget.audio.playNext(t);
                  widget.onShowSnack('Added to Play Next');
                } else if (v == 'add_queue') {
                  widget.audio.addToQueue(t);
                  widget.onShowSnack('Added to queue');
                } else if (v == 'download_offline' &&
                    widget.offlineMusic != null) {
                  await widget.offlineMusic!.downloadTrack(
                    t,
                    playlistId: playlistId,
                  );
                  final offline = widget.offlineMusic!;
                  if (offline.hasOfflineCopy(t)) {
                    widget.onShowSnack('"${t['title']}" is saved for offline');
                  } else {
                    widget.onShowSnack(
                      offline.lastError ?? 'Download did not finish',
                    );
                  }
                } else if (v == 'remove_offline' &&
                    widget.offlineMusic != null) {
                  await widget.offlineMusic!.removeTrackOffline(tid);
                  widget.onShowSnack('Removed from offline cache');
                } else if (v == 'add_pl') {
                  await _showAddToPlaylistDialog(tid);
                } else if (v == 'remove_pl' && playlistId != null) {
                  await widget.api.removeFromPlaylist(playlistId, tid);
                  await widget.onLoadPlaylists();
                  if (mounted) {
                    setState(() {
                      final updated = widget.playlists
                          .cast<Map<String, dynamic>?>()
                          .firstWhere(
                            (p) => p?['id'] == playlistId,
                            orElse: () => null,
                          );
                      _activePlaylist = updated;
                    });
                    widget.onShowSnack('Removed from playlist');
                  }
                } else if (v == 'go_album') {
                  setState(() {
                    _ytmSub = 'library';
                    _activePlaylist = null;
                    _musicQuery = (t['album'] as String?) ?? '';
                  });
                  widget.onLoadMusicLibrary(_musicQuery);
                } else if (v == 'go_artist') {
                  setState(() {
                    _ytmSub = 'library';
                    _activePlaylist = null;
                    _musicQuery = (t['artist'] as String?) ?? '';
                  });
                  widget.onLoadMusicLibrary(_musicQuery);
                } else if (v == 'share') {
                  await Clipboard.setData(
                    ClipboardData(text: '${t['title']} - ${t['artist']}'),
                  );
                  widget.onShowSnack('Track info copied');
                } else if (v == 'pin') {
                  widget.onShowSnack('Pinned "${t['title']}"');
                }
              },
              itemBuilder: (_) => [
                PopupMenuItem(
                  value: 'toggle_fav',
                  child: ListTile(
                    dense: true,
                    leading: Icon(
                      t['is_favorite'] == true
                          ? Icons.favorite
                          : Icons.favorite_border,
                      color: t['is_favorite'] == true
                          ? Colors.pinkAccent
                          : null,
                    ),
                    title: Text(
                      t['is_favorite'] == true
                          ? 'Remove from favorites'
                          : 'Add to favorites',
                    ),
                  ),
                ),
                const PopupMenuItem(
                  value: 'play_next',
                  child: ListTile(
                    dense: true,
                    leading: Icon(Icons.playlist_play),
                    title: Text('Play next'),
                  ),
                ),
                const PopupMenuItem(
                  value: 'add_queue',
                  child: ListTile(
                    dense: true,
                    leading: Icon(Icons.queue_music),
                    title: Text('Add to queue'),
                  ),
                ),
                if (widget.offlineMusic != null)
                  isOffline
                      ? const PopupMenuItem(
                          value: 'remove_offline',
                          child: ListTile(
                            dense: true,
                            leading: Icon(
                              Icons.delete_sweep_outlined,
                              color: Colors.orangeAccent,
                            ),
                            title: Text('Remove offline'),
                          ),
                        )
                      : const PopupMenuItem(
                          value: 'download_offline',
                          child: ListTile(
                            dense: true,
                            leading: Icon(Icons.download_for_offline_outlined),
                            title: Text('Download offline'),
                          ),
                        ),
                const PopupMenuItem(
                  value: 'add_pl',
                  child: ListTile(
                    dense: true,
                    leading: Icon(Icons.playlist_add),
                    title: Text('Save to playlist'),
                  ),
                ),
                if (playlistId != null)
                  const PopupMenuItem(
                    value: 'remove_pl',
                    child: ListTile(
                      dense: true,
                      leading: Icon(
                        Icons.delete_outline,
                        color: Colors.redAccent,
                      ),
                      title: Text('Remove from playlist'),
                    ),
                  ),
                const PopupMenuItem(
                  value: 'go_album',
                  child: ListTile(
                    dense: true,
                    leading: Icon(Icons.album_outlined),
                    title: Text('Go to album'),
                  ),
                ),
                const PopupMenuItem(
                  value: 'go_artist',
                  child: ListTile(
                    dense: true,
                    leading: Icon(Icons.person_outline),
                    title: Text('Go to artist'),
                  ),
                ),
                const PopupMenuItem(
                  value: 'share',
                  child: ListTile(
                    dense: true,
                    leading: Icon(Icons.share_outlined),
                    title: Text('Share'),
                  ),
                ),
                const PopupMenuItem(
                  value: 'pin',
                  child: ListTile(
                    dense: true,
                    leading: Icon(Icons.push_pin_outlined),
                    title: Text('Pin to Listen again'),
                  ),
                ),
              ],
            ),
          ],
        ),
        onLongPress: onToggleSelect,
        onTap: selecting
            ? onToggleSelect
            : () => widget.audio.playFromQueue(t, queueList),
      ),
    );
  }

  Future<void> _showAddToPlaylistDialog(int trackId) async {
    await widget.onLoadPlaylists();
    if (!mounted) return;
    showModalBottomSheet(
      context: context,
      backgroundColor: widget.mutedBg,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              title: Text(
                'Add to playlist',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
            ...widget.playlists.map((pl) {
              return ListTile(
                leading: const Icon(Icons.queue_music),
                title: Text(pl['name'] as String),
                onTap: () async {
                  Navigator.pop(ctx);
                  await widget.api.addToPlaylist(pl['id'] as int, trackId);
                  await widget.onLoadPlaylists();
                  widget.onShowSnack('Added to ${pl['name']}');
                },
              );
            }),
          ],
        ),
      ),
    );
  }

  List<dynamic> _dedupeTracksById(List<dynamic> raw) {
    final seen = <int>{};
    final out = <dynamic>[];
    for (final item in raw) {
      if (item is Map) {
        final id = (item['id'] as num?)?.toInt();
        if (id != null && !seen.add(id)) continue;
      }
      out.add(item);
    }
    return out;
  }

  Widget _buildMusicLibraryView() {
    final sorted = AppFormatters.sortedTracks(
      _dedupeTracksById(widget.musicLibrary),
      _librarySort,
    );
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 6),
          child: TextField(
            decoration: InputDecoration(
              hintText: 'Search songs, artists, albums...',
              prefixIcon: const Icon(Icons.search, size: 20),
              filled: true,
              fillColor: widget.mutedBg,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none,
              ),
            ),
            onChanged: (v) {
              _musicQuery = v;
              widget.onLoadMusicLibrary(v);
            },
          ),
        ),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(18, 2, 18, 6),
          child: Row(
            children: [
              for (final f in [
                ('tracks', 'Tracks'),
                ('favorites', 'Favorites'),
                ('albums', 'Albums'),
                ('artists', 'Artists'),
                ('genres', 'Genres'),
                if (widget.offlineMusic != null) ('offline', 'Offline'),
              ]) ...[
                ChoiceChip(
                  label: Text(f.$2, style: const TextStyle(fontSize: 12)),
                  selected: _libFilter == f.$1,
                  onSelected: (_) => _loadLibGroup(f.$1),
                ),
                const SizedBox(width: 6),
              ],
            ],
          ),
        ),
        if (_libFilter == 'tracks')
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 2, 18, 4),
            child: Row(
              children: [
                PopupMenuButton<String>(
                  onSelected: (v) => setState(() => _librarySort = v),
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 'title', child: Text('Title A–Z')),
                    PopupMenuItem(value: 'artist', child: Text('Artist')),
                    PopupMenuItem(value: 'duration', child: Text('Duration')),
                    PopupMenuItem(value: 'plays', child: Text('Most Played')),
                  ],
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.sort, size: 18),
                      const SizedBox(width: 6),
                      Text(
                        'Sort (${_librarySort.toUpperCase()})',
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
                const Spacer(),
                Text(
                  '${sorted.length} tracks',
                  style: TextStyle(fontSize: 12, color: widget.mutedFg),
                ),
              ],
            ),
          ),
        if (_selectingLibraryTracks)
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 2, 18, 4),
            child: Row(
              children: [
                Text(
                  '${_selectedLibraryTrackIds.length} selected',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () {
                    setState(() {
                      if (_selectedLibraryTrackIds.length == sorted.length) {
                        _selectedLibraryTrackIds.clear();
                        _selectingLibraryTracks = false;
                      } else {
                        _selectedLibraryTrackIds.addAll(
                          sorted.map((e) => e['id'] as int),
                        );
                      }
                    });
                  },
                  child: Text(
                    _selectedLibraryTrackIds.length == sorted.length
                        ? 'Clear'
                        : 'All',
                  ),
                ),
                TextButton(
                  onPressed: () => setState(() {
                    _selectingLibraryTracks = false;
                    _selectedLibraryTrackIds.clear();
                  }),
                  child: const Text('Cancel'),
                ),
                FilledButton.icon(
                  onPressed: _selectedLibraryTrackIds.isEmpty
                      ? null
                      : () async {
                          final nameCtrl = TextEditingController();
                          final ok = await showDialog<bool>(
                            context: context,
                            builder: (ctx) => AlertDialog(
                              title: const Text('Add Selected to Playlist'),
                              content: TextField(
                                controller: nameCtrl,
                                decoration: const InputDecoration(
                                  hintText: 'Playlist name',
                                ),
                              ),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.pop(ctx, false),
                                  child: const Text('Cancel'),
                                ),
                                FilledButton(
                                  onPressed: () => Navigator.pop(ctx, true),
                                  child: const Text('Save'),
                                ),
                              ],
                            ),
                          );
                          if (ok == true && nameCtrl.text.trim().isNotEmpty) {
                            await widget.api.createPlaylist(
                              nameCtrl.text.trim(),
                              _selectedLibraryTrackIds.toList(),
                            );
                            await widget.onLoadPlaylists();
                            setState(() {
                              _selectingLibraryTracks = false;
                              _selectedLibraryTrackIds.clear();
                            });
                            widget.onShowSnack('Saved to playlist');
                          }
                        },
                  icon: const Icon(Icons.playlist_add, size: 16),
                  label: const Text('Playlist'),
                ),
              ],
            ),
          ),
        Expanded(
          child: _libFilter == 'offline'
              ? _buildOfflineView()
              : _libFilter == 'favorites'
              ? _buildFavoritesView()
              : _libFilter != 'tracks'
              ? _buildLibraryGroupList()
              : sorted.isEmpty
              ? Center(
                  child: Text(
                    'No songs found',
                    style: TextStyle(color: widget.mutedFg),
                  ),
                )
              : ListView.builder(
                  itemCount: sorted.length,
                  itemBuilder: (_, idx) {
                    final tr = sorted[idx] as Map<String, dynamic>;
                    final tid = tr['id'] as int;
                    return _buildYtmTrackRow(
                      tr,
                      sorted,
                      selecting: _selectingLibraryTracks,
                      selectedIds: _selectedLibraryTrackIds,
                      onToggleSelect: () => setState(() {
                        if (_selectedLibraryTrackIds.contains(tid)) {
                          _selectedLibraryTrackIds.remove(tid);
                          if (_selectedLibraryTrackIds.isEmpty) {
                            _selectingLibraryTracks = false;
                          }
                        } else {
                          _selectingLibraryTracks = true;
                          _selectedLibraryTrackIds.add(tid);
                        }
                      }),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildFavoritesView() {
    if (_loadingLibGroup) {
      return const Center(child: CircularProgressIndicator());
    }
    final favSorted = AppFormatters.sortedTracks(
      _dedupeTracksById(_favorites),
      _librarySort,
    );
    if (favSorted.isEmpty) {
      return Center(
        child: Text(
          'No favorite songs yet.\nTap the heart icon in Now Playing or ⋮ -> Add to favorites.',
          textAlign: TextAlign.center,
          style: TextStyle(color: widget.mutedFg),
        ),
      );
    }
    return ListView.builder(
      itemCount: favSorted.length,
      itemBuilder: (_, idx) {
        final tr = favSorted[idx] as Map<String, dynamic>;
        final tid = tr['id'] as int;
        return _buildYtmTrackRow(
          tr,
          favSorted,
          selecting: _selectingLibraryTracks,
          selectedIds: _selectedLibraryTrackIds,
          onToggleSelect: () {
            setState(() {
              if (_selectedLibraryTrackIds.contains(tid)) {
                _selectedLibraryTrackIds.remove(tid);
                if (_selectedLibraryTrackIds.isEmpty) {
                  _selectingLibraryTracks = false;
                }
              } else {
                _selectingLibraryTracks = true;
                _selectedLibraryTrackIds.add(tid);
              }
            });
          },
        );
      },
    );
  }

  Widget _buildLibraryGroupList() {
    if (_loadingLibGroup) {
      return const Center(child: CircularProgressIndicator());
    }
    final items = _libFilter == 'albums'
        ? _albums
        : _libFilter == 'artists'
        ? _artists
        : _genres;
    if (items.isEmpty) {
      return Center(
        child: Text(
          'No $_libFilter found',
          style: TextStyle(color: widget.mutedFg),
        ),
      );
    }
    return ListView.builder(
      itemCount: items.length,
      itemBuilder: (_, idx) {
        final item = items[idx] as Map<String, dynamic>;
        final covId = item['cover_track_id'] as int?;
        final title = _libFilter == 'albums'
            ? (item['album'] as String? ?? 'Unknown Album')
            : _libFilter == 'artists'
            ? (item['artist'] as String? ?? 'Unknown Artist')
            : (item['genre'] as String? ?? 'Unknown Genre');
        final subtitle = _libFilter == 'albums'
            ? '${item['album_artist'] ?? ''} • ${item['track_count']} tracks'
            : _libFilter == 'artists'
            ? '${item['album_count']} albums • ${item['track_count']} tracks'
            : '${item['track_count']} tracks';
        return ListTile(
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 18,
            vertical: 2,
          ),
          leading: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: covId != null
                ? AuthNetworkImage(
                    url: widget.api.musicCoverUrl(covId),
                    api: widget.api,
                    width: 48,
                    height: 48,
                    fit: BoxFit.cover,
                    errorWidget: (_, _, _) => Container(
                      width: 48,
                      height: 48,
                      color: widget.mutedBg,
                      child: const Icon(Icons.album, color: Colors.white38),
                    ),
                  )
                : Container(
                    width: 48,
                    height: 48,
                    color: widget.mutedBg,
                    child: const Icon(Icons.album, color: Colors.white38),
                  ),
          ),
          title: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          subtitle: Text(
            subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12, color: widget.mutedFg),
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _openGroupDetail(
            title: title,
            album: _libFilter == 'albums' ? title : null,
            artist: _libFilter == 'artists' ? title : null,
            genre: _libFilter == 'genres' ? title : null,
          ),
        );
      },
    );
  }

  Future<void> _openGroupDetail({
    required String title,
    String? album,
    String? artist,
    String? genre,
  }) async {
    try {
      final res = await widget.api.getMusicLibrary(
        '',
        300,
        0,
        album,
        artist,
        genre,
      );
      final tracks = (res['tracks'] as List<dynamic>?) ?? [];
      if (!mounted) return;
      _showTrackCollectionSheet(title, tracks);
    } catch (e) {
      if (mounted) widget.onShowSnack('Failed to load tracks: $e');
    }
  }

  Future<void> _openSmartPlaylist(String slug, String title) async {
    try {
      final res = await widget.api.getSmartPlaylistDetail(slug);
      final tracks = (res['tracks'] as List<dynamic>?) ?? [];
      if (!mounted) return;
      _showTrackCollectionSheet(title, tracks);
    } catch (e) {
      if (mounted) widget.onShowSnack('Failed to load smart playlist: $e');
    }
  }

  void _showTrackCollectionSheet(String title, List<dynamic> tracks) {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF101014),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) => DraggableScrollableSheet(
        initialChildSize: 0.78,
        maxChildSize: 0.94,
        minChildSize: 0.45,
        expand: false,
        builder: (_, ctrl) => Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 14, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        Text(
                          '${tracks.length} tracks',
                          style: TextStyle(fontSize: 12, color: widget.mutedFg),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'Play All',
                    icon: const Icon(
                      Icons.play_circle_fill,
                      color: Color(0xFF38BDF8),
                      size: 32,
                    ),
                    onPressed: tracks.isEmpty
                        ? null
                        : () {
                            Navigator.pop(ctx);
                            widget.audio.playFromQueue(
                              tracks.first as Map<String, dynamic>,
                              tracks,
                            );
                          },
                  ),
                  IconButton(
                    tooltip: 'Shuffle',
                    icon: const Icon(Icons.shuffle),
                    onPressed: tracks.isEmpty
                        ? null
                        : () {
                            Navigator.pop(ctx);
                            final s = List<dynamic>.from(tracks)..shuffle();
                            widget.audio.playFromQueue(
                              s.first as Map<String, dynamic>,
                              s,
                            );
                          },
                  ),
                  if (widget.offlineMusic != null)
                    IconButton(
                      tooltip: 'Download Offline',
                      icon: const Icon(Icons.download_for_offline_outlined),
                      onPressed: tracks.isEmpty
                          ? null
                          : () {
                              widget.offlineMusic!.downloadTracks(tracks);
                              widget.onShowSnack(
                                'Downloading ${tracks.length} tracks offline',
                              );
                            },
                    ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: tracks.isEmpty
                  ? Center(
                      child: Text(
                        'No tracks',
                        style: TextStyle(color: widget.mutedFg),
                      ),
                    )
                  : ListView.builder(
                      controller: ctrl,
                      itemCount: tracks.length,
                      itemBuilder: (_, idx) => _buildYtmTrackRow(
                        tracks[idx] as Map<String, dynamic>,
                        tracks,
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  void _openCreatePlaylistModal() {
    showCreatePlaylistModal(
      context: context,
      api: widget.api,
      musicLibrary: widget.musicLibrary,
      onCreated: widget.onLoadPlaylists,
    );
  }

  Widget _buildPlaylistsListView() {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 6, 18, 6),
          child: _selectingPlaylists
              ? Row(
                  children: [
                    Text(
                      '${_selectedPlaylistIds.length} selected',
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    const Spacer(),
                    TextButton(
                      onPressed: () {
                        setState(() {
                          if (_selectedPlaylistIds.length ==
                              widget.playlists.length) {
                            _selectedPlaylistIds.clear();
                            _selectingPlaylists = false;
                          } else {
                            _selectedPlaylistIds.addAll(
                              widget.playlists.map((p) => p['id'] as int),
                            );
                          }
                        });
                      },
                      child: Text(
                        _selectedPlaylistIds.length == widget.playlists.length
                            ? 'Clear'
                            : 'All',
                      ),
                    ),
                    TextButton(
                      onPressed: () => setState(() {
                        _selectingPlaylists = false;
                        _selectedPlaylistIds.clear();
                      }),
                      child: const Text('Cancel'),
                    ),
                    FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: Colors.redAccent,
                      ),
                      onPressed: _selectedPlaylistIds.isEmpty
                          ? null
                          : () async {
                              await widget.api.deletePlaylists(
                                _selectedPlaylistIds.toList(),
                              );
                              setState(() {
                                _selectingPlaylists = false;
                                _selectedPlaylistIds.clear();
                              });
                              await widget.onLoadPlaylists();
                              widget.onShowSnack('Playlist(s) deleted');
                            },
                      icon: const Icon(Icons.delete_outline, size: 16),
                      label: const Text('Delete'),
                    ),
                  ],
                )
              : Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'Your playlists',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: widget.mutedFg,
                      ),
                    ),
                    if (!widget.api.isReadOnly)
                      FilledButton.icon(
                        onPressed: _openCreatePlaylistModal,
                        icon: const Icon(Icons.add, size: 16),
                        label: const Text('New Playlist'),
                      ),
                  ],
                ),
        ),
        Expanded(
          child: widget.playlists.isEmpty
              ? Center(
                  child: Text(
                    'No playlists yet',
                    style: TextStyle(color: widget.mutedFg),
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.all(14),
                  itemCount: widget.playlists.length,
                  itemBuilder: (_, idx) {
                    final pl = widget.playlists[idx] as Map<String, dynamic>;
                    final plId = pl['id'] as int;
                    final tracks = (pl['tracks'] as List<dynamic>?) ?? [];
                    final durStr = AppFormatters.fmtTotalPlaylistDur(tracks);
                    final isSelected = _selectedPlaylistIds.contains(plId);
                    void togglePl() {
                      setState(() {
                        if (_selectedPlaylistIds.contains(plId)) {
                          _selectedPlaylistIds.remove(plId);
                          if (_selectedPlaylistIds.isEmpty) {
                            _selectingPlaylists = false;
                          }
                        } else {
                          _selectingPlaylists = true;
                          _selectedPlaylistIds.add(plId);
                        }
                      });
                    }

                    return ListTile(
                      selected: isSelected,
                      selectedTileColor: const Color(0xFF38BDF8)
                          .withValues(alpha: 0.14),
                      leading: Stack(
                        children: [
                          _buildPlaylistCollage(tracks, size: 48, radius: 8),
                          if (_selectingPlaylists)
                            Positioned(
                              right: 2,
                              top: 2,
                              child: Icon(
                                isSelected
                                    ? Icons.check_circle
                                    : Icons.radio_button_unchecked,
                                size: 18,
                                color: isSelected
                                    ? const Color(0xFF38BDF8)
                                    : Colors.white,
                              ),
                            ),
                        ],
                      ),
                      title: Text(
                        pl['name'] as String,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      subtitle: Text(
                        '${pl['track_count']} track(s)${durStr.isNotEmpty ? ' • $durStr' : ''}',
                      ),
                      trailing: PopupMenuButton<String>(
                        icon: Icon(
                          Icons.more_vert,
                          size: 18,
                          color: widget.mutedFg,
                        ),
                        onSelected: (v) async {
                          if (v == 'play' && tracks.isNotEmpty) {
                            widget.audio.playFromQueue(
                              tracks.first as Map<String, dynamic>,
                              tracks,
                            );
                          } else if (v == 'shuffle' && tracks.isNotEmpty) {
                            final s = List<dynamic>.from(tracks)..shuffle();
                            widget.audio.playFromQueue(
                              s.first as Map<String, dynamic>,
                              s,
                            );
                          } else if (v == 'delete') {
                            await widget.api.deletePlaylist(plId);
                            await widget.onLoadPlaylists();
                            widget.onShowSnack('Deleted "${pl['name']}"');
                          }
                        },
                        itemBuilder: (_) => const [
                          PopupMenuItem(value: 'play', child: Text('Play')),
                          PopupMenuItem(
                            value: 'shuffle',
                            child: Text('Shuffle play'),
                          ),
                          PopupMenuItem(
                            value: 'delete',
                            child: Text('Delete playlist'),
                          ),
                        ],
                      ),
                      onLongPress: togglePl,
                      onTap: _selectingPlaylists
                          ? togglePl
                          : () => setState(() => _activePlaylist = pl),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildPlaylistCollage(
    List<dynamic> tracks, {
    double size = 168,
    double radius = 14,
  }) {
    final covers = tracks
        .take(4)
        .map((t) => (t['id'] as int?) ?? 0)
        .where((id) => id > 0)
        .toList();
    if (covers.isEmpty) {
      return Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: widget.mutedBg,
          borderRadius: BorderRadius.circular(radius),
        ),
        child: Icon(Icons.queue_music, size: size * 0.4, color: Colors.white54),
      );
    }
    if (covers.length < 4) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: AuthNetworkImage(
          url: widget.api.musicCoverUrl(covers.first),
          api: widget.api,
          width: size,
          height: size,
          fit: BoxFit.cover,
          errorWidget: (_, _, _) =>
              Container(width: size, height: size, color: widget.mutedBg),
        ),
      );
    }
    final half = size / 2;
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: SizedBox(
        width: size,
        height: size,
        child: Wrap(
          children: covers.map((id) {
            return AuthNetworkImage(
              url: widget.api.musicCoverUrl(id),
              api: widget.api,
              width: half,
              height: half,
              fit: BoxFit.cover,
              errorWidget: (_, _, _) =>
                  Container(width: half, height: half, color: widget.mutedBg),
            );
          }).toList(),
        ),
      ),
    );
  }

  Widget _buildPlaylistDetailView(Map<String, dynamic> pl) {
    final plId = pl['id'] as int;
    final rawTracks = (pl['tracks'] as List<dynamic>?) ?? [];
    var tracks = AppFormatters.sortedTracks(rawTracks, _playlistSort);
    if (_playlistSearchQuery.trim().isNotEmpty) {
      final ql = _playlistSearchQuery.trim().toLowerCase();
      tracks = tracks
          .where(
            (t) =>
                (t['title'] ?? '').toString().toLowerCase().contains(ql) ||
                (t['artist'] ?? '').toString().toLowerCase().contains(ql),
          )
          .toList();
    }
    final durStr = AppFormatters.fmtTotalPlaylistDur(rawTracks);
    final isPlayingThis =
        widget.audio.isPlaying &&
        widget.audio.currentTrack != null &&
        rawTracks.any((t) => t['id'] == widget.audio.currentTrack!['id']);

    return ListView(
      padding: const EdgeInsets.only(bottom: 24),
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            children: [
              IconButton(
                icon: const Icon(Icons.arrow_back),
                onPressed: () => setState(() {
                  _activePlaylist = null;
                  _selectingPlaylistTracks = false;
                  _selectedPlaylistTrackIds.clear();
                  _findingInPlaylist = false;
                  _playlistSearchQuery = '';
                }),
              ),
              const Spacer(),
              if (_selectingPlaylistTracks) ...[
                Text(
                  '${_selectedPlaylistTrackIds.length} selected',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                TextButton(
                  onPressed: () => setState(() {
                    _selectingPlaylistTracks = false;
                    _selectedPlaylistTrackIds.clear();
                  }),
                  child: const Text('Cancel'),
                ),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: Colors.redAccent,
                  ),
                  onPressed: _selectedPlaylistTrackIds.isEmpty
                      ? null
                      : () async {
                          for (final tid in _selectedPlaylistTrackIds) {
                            await widget.api.removeFromPlaylist(plId, tid);
                          }
                          await widget.onLoadPlaylists();
                          if (mounted) {
                            setState(() {
                              _selectingPlaylistTracks = false;
                              _selectedPlaylistTrackIds.clear();
                              _activePlaylist = widget.playlists
                                  .cast<Map<String, dynamic>?>()
                                  .firstWhere(
                                    (p) => p?['id'] == plId,
                                    orElse: () => null,
                                  );
                            });
                            widget.onShowSnack('Removed from playlist');
                          }
                        },
                  icon: const Icon(Icons.delete_outline, size: 16),
                  label: const Text('Remove'),
                ),
              ],
            ],
          ),
        ),
        if (_findingInPlaylist)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 6),
            child: TextField(
              autofocus: true,
              decoration: InputDecoration(
                hintText: 'Find in playlist...',
                prefixIcon: const Icon(Icons.search, size: 18),
                suffixIcon: IconButton(
                  icon: const Icon(Icons.close, size: 18),
                  onPressed: () => setState(() {
                    _findingInPlaylist = false;
                    _playlistSearchQuery = '';
                  }),
                ),
                filled: true,
                fillColor: widget.mutedBg,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none,
                ),
              ),
              onChanged: (v) => setState(() => _playlistSearchQuery = v),
            ),
          ),
        Center(
          child: Stack(
            children: [
              _buildPlaylistCollage(rawTracks, size: 176, radius: 14),
              Positioned(
                right: 8,
                bottom: 8,
                child: GestureDetector(
                  onTap: _openCreatePlaylistModal,
                  child: Container(
                    width: 34,
                    height: 34,
                    decoration: const BoxDecoration(
                      color: Colors.white,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.edit_outlined,
                      size: 18,
                      color: Colors.black,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Center(
          child: Text(
            pl['name'] as String? ?? 'Playlist',
            style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w800),
            textAlign: TextAlign.center,
          ),
        ),
        const SizedBox(height: 6),
        Center(
          child: Text(
            'Playlist • ${rawTracks.length} tracks${durStr.isNotEmpty ? ' • $durStr' : ''}',
            style: TextStyle(fontSize: 13, color: widget.mutedFg),
          ),
        ),
        const SizedBox(height: 18),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            CircleAvatar(
              radius: 22,
              backgroundColor: widget.mutedBg,
              child: IconButton(
                icon: const Icon(Icons.shuffle, size: 20),
                onPressed: () {
                  if (tracks.isEmpty) return;
                  final shuffled = List<dynamic>.from(tracks)..shuffle();
                  widget.audio.playFromQueue(
                    shuffled.first as Map<String, dynamic>,
                    shuffled,
                  );
                },
              ),
            ),
            const SizedBox(width: 22),
            GestureDetector(
              onTap: () {
                if (isPlayingThis) {
                  widget.audio.togglePlay();
                } else if (tracks.isNotEmpty) {
                  widget.audio.playFromQueue(
                    tracks.first as Map<String, dynamic>,
                    tracks,
                  );
                }
              },
              child: Container(
                width: 60,
                height: 60,
                decoration: const BoxDecoration(
                  color: Colors.white,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  isPlayingThis ? Icons.pause : Icons.play_arrow,
                  size: 32,
                  color: Colors.black,
                ),
              ),
            ),
            const SizedBox(width: 22),
            if (widget.offlineMusic != null) ...[
              CircleAvatar(
                radius: 22,
                backgroundColor: widget.mutedBg,
                child: IconButton(
                  tooltip: 'Download Playlist Offline',
                  icon: const Icon(
                    Icons.download_for_offline_outlined,
                    size: 20,
                  ),
                  onPressed: tracks.isEmpty
                      ? null
                      : () {
                          widget.offlineMusic!.downloadTracks(
                            tracks,
                            playlistId: plId,
                          );
                          widget.onShowSnack(
                            'Downloading ${tracks.length} tracks offline',
                          );
                        },
                ),
              ),
              const SizedBox(width: 14),
            ],
            CircleAvatar(
              radius: 22,
              backgroundColor: widget.mutedBg,
              child: PopupMenuButton<String>(
                icon: const Icon(Icons.more_vert, size: 20),
                onSelected: (v) async {
                  if (v == 'shuffle' && tracks.isNotEmpty) {
                    final s = List<dynamic>.from(tracks)..shuffle();
                    widget.audio.playFromQueue(
                      s.first as Map<String, dynamic>,
                      s,
                    );
                  } else if (v == 'find') {
                    setState(() => _findingInPlaylist = !_findingInPlaylist);
                  } else if (v == 'play_next' && tracks.isNotEmpty) {
                    for (final t in tracks.reversed) {
                      widget.audio.queue.insert(
                        (widget.audio.currentIndex + 1).clamp(
                          0,
                          widget.audio.queue.length,
                        ),
                        Map<String, dynamic>.from(t as Map),
                      );
                    }
                    widget.onShowSnack('Queued playlist next');
                  } else if (v == 'add_queue' && tracks.isNotEmpty) {
                    for (final t in tracks) {
                      widget.audio.queue.add(
                        Map<String, dynamic>.from(t as Map),
                      );
                    }
                    widget.onShowSnack('Added playlist to queue');
                  } else if (v == 'save_pl' && tracks.isNotEmpty) {
                    final nameCtrl = TextEditingController();
                    final ok = await showDialog<bool>(
                      context: context,
                      builder: (ctx) => AlertDialog(
                        title: const Text('Save to Playlist'),
                        content: TextField(
                          controller: nameCtrl,
                          decoration: const InputDecoration(
                            hintText: 'Playlist name',
                          ),
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(ctx, false),
                            child: const Text('Cancel'),
                          ),
                          FilledButton(
                            onPressed: () => Navigator.pop(ctx, true),
                            child: const Text('Save'),
                          ),
                        ],
                      ),
                    );
                    if (ok == true && nameCtrl.text.trim().isNotEmpty) {
                      await widget.api.createPlaylist(
                        nameCtrl.text.trim(),
                        tracks.map((e) => e['id'] as int).toList(),
                      );
                      await widget.onLoadPlaylists();
                      widget.onShowSnack('Saved to ${nameCtrl.text.trim()}');
                    }
                  } else if (v == 'share') {
                    await Clipboard.setData(
                      ClipboardData(
                        text: '${pl['name']} (${rawTracks.length} tracks)',
                      ),
                    );
                    widget.onShowSnack('Playlist info copied');
                  } else if (v == 'delete') {
                    await widget.api.deletePlaylist(plId);
                    await widget.onLoadPlaylists();
                    if (mounted) {
                      setState(() => _activePlaylist = null);
                      widget.onShowSnack('Deleted "${pl['name']}"');
                    }
                  } else if (v == 'pin') {
                    widget.onShowSnack(
                      'Pinned "${pl['name']}" to Listen again',
                    );
                  }
                },
                itemBuilder: (_) => const [
                  PopupMenuItem(
                    value: 'shuffle',
                    child: ListTile(
                      dense: true,
                      leading: Icon(Icons.shuffle),
                      title: Text('Shuffle play'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'find',
                    child: ListTile(
                      dense: true,
                      leading: Icon(Icons.search),
                      title: Text('Find in playlist'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'play_next',
                    child: ListTile(
                      dense: true,
                      leading: Icon(Icons.playlist_play),
                      title: Text('Play next'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'add_queue',
                    child: ListTile(
                      dense: true,
                      leading: Icon(Icons.queue_music),
                      title: Text('Add to queue'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'save_pl',
                    child: ListTile(
                      dense: true,
                      leading: Icon(Icons.playlist_add),
                      title: Text('Save to playlist'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'share',
                    child: ListTile(
                      dense: true,
                      leading: Icon(Icons.share_outlined),
                      title: Text('Share'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'delete',
                    child: ListTile(
                      dense: true,
                      leading: Icon(
                        Icons.delete_outline,
                        color: Colors.redAccent,
                      ),
                      title: Text('Delete playlist'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'pin',
                    child: ListTile(
                      dense: true,
                      leading: Icon(Icons.push_pin_outlined),
                      title: Text('Pin to Listen again'),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 4),
          child: Row(
            children: [
              PopupMenuButton<String>(
                onSelected: (v) => setState(() => _playlistSort = v),
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'default', child: Text('Default order')),
                  PopupMenuItem(value: 'title', child: Text('Title A–Z')),
                  PopupMenuItem(value: 'artist', child: Text('Artist')),
                  PopupMenuItem(value: 'duration', child: Text('Duration')),
                ],
                child: const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.sort, size: 18),
                    SizedBox(width: 8),
                    Text(
                      'Sort',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        ...tracks.map((t) {
          final tm = t as Map<String, dynamic>;
          final tid = tm['id'] as int;
          return _buildYtmTrackRow(
            tm,
            tracks,
            playlistId: plId,
            selecting: _selectingPlaylistTracks,
            selectedIds: _selectedPlaylistTrackIds,
            onToggleSelect: () => setState(() {
              if (_selectedPlaylistTrackIds.contains(tid)) {
                _selectedPlaylistTrackIds.remove(tid);
                if (_selectedPlaylistTrackIds.isEmpty) {
                  _selectingPlaylistTracks = false;
                }
              } else {
                _selectingPlaylistTracks = true;
                _selectedPlaylistTrackIds.add(tid);
              }
            }),
          );
        }),
      ],
    );
  }

  Widget _ytmChip(String label, String key) {
    return ChoiceChip(
      label: Text(label),
      selected: _ytmSub == key,
      onSelected: (_) {
        setState(() => _ytmSub = key);
        if (key == 'home') widget.onLoadMusicHome(_ytmRange);
        if (key == 'library') widget.onLoadMusicLibrary(_musicQuery);
        if (key == 'playlists') widget.onLoadPlaylists();
      },
    );
  }

  Widget _recapStat(String val, String lbl) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          val,
          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
        ),
        Text(lbl, style: TextStyle(fontSize: 11, color: widget.mutedFg)),
      ],
    );
  }

  Widget _buildRemoteResumeBanner(Map<String, dynamic> session) {
    final track = session['track'] as Map<String, dynamic>?;
    if (track == null) return const SizedBox.shrink();
    final deviceName = (session['device_name'] as String?) ?? 'Another device';
    final title = (track['title'] as String?) ?? 'Track';
    final posMs = (session['position_ms'] as num?)?.toInt() ?? 0;
    final posStr = AppFormatters.fmtTrackDur((posMs / 1000).round());
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF38BDF8).withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: const Color(0xFF38BDF8).withValues(alpha: 0.35),
        ),
      ),
      child: Row(
        children: [
          const Icon(Icons.devices_rounded, color: Color(0xFF38BDF8), size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: InkWell(
              onTap: () {
                setState(() => _dismissedRemoteBanner = true);
                widget.audio.playFromQueue(
                  track,
                  [track],
                  initialPosition: posMs > 0
                      ? Duration(milliseconds: posMs)
                      : null,
                );
              },
              child: Text(
                'Resume from $deviceName • $title ($posStr)',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.close, size: 16),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
            onPressed: () => setState(() => _dismissedRemoteBanner = true),
          ),
        ],
      ),
    );
  }

  Widget _buildOfflineView() {
    final offline = widget.offlineMusic;
    if (offline == null) {
      return const Center(child: Text('Offline cache unavailable'));
    }
    final tracks = offline.offlineTracks;
    final mbUsed = (offline.totalBytesUsed / (1024 * 1024)).toStringAsFixed(1);
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 6, 18, 8),
          child: Row(
            children: [
              Text(
                '${tracks.length} offline • $mbUsed MB',
                style: TextStyle(
                  fontSize: 12,
                  color: widget.mutedFg,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const Spacer(),
              if (offline.isDownloading)
                TextButton.icon(
                  onPressed: offline.cancelDownloads,
                  icon: const Icon(
                    Icons.stop_circle_outlined,
                    size: 16,
                    color: Colors.orangeAccent,
                  ),
                  label: Text('Cancel (${offline.activeDownloadsCount})'),
                ),
            ],
          ),
        ),
        Expanded(
          child: tracks.isEmpty
              ? Center(
                  child: Text(
                    'No offline tracks yet.\nTap ⋮ -> Download offline on any track or playlist.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: widget.mutedFg),
                  ),
                )
              : ListView.builder(
                  itemCount: tracks.length,
                  itemBuilder: (_, idx) {
                    final tr = tracks[idx];
                    return _buildYtmTrackRow(tr, tracks);
                  },
                ),
        ),
        if (offline.lastError != null && offline.lastError!.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 0, 18, 12),
            child: Text(
              offline.lastError!,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.orangeAccent, fontSize: 12),
            ),
          ),
      ],
    );
  }
}
