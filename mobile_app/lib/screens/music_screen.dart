import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../core/app_theme.dart';
import '../services/api_client.dart';
import '../services/audio_controller.dart';
import '../widgets/dialogs.dart';

class MusicScreen extends StatefulWidget {
  final CloudApiClient api;
  final AudioController audio;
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

  @override
  Widget build(BuildContext context) {
    final stats = (widget.musicHome['stats'] as Map<String, dynamic>?) ?? {};
    final quickPicks = (widget.musicHome['quick_picks'] as List<dynamic>?) ?? [];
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
              const SizedBox(width: 6),
              IconButton(
                icon: const Icon(Icons.refresh, size: 20),
                tooltip: 'Refresh Music',
                onPressed: () => widget.onRefreshMusic(_ytmRange, _musicQuery),
              ),
            ],
          ),
        ),
        Expanded(
          child: widget.appLoading
              ? const Center(child: CircularProgressIndicator())
              : _ytmSub == 'home'
                  ? ListView(
                      padding: const EdgeInsets.fromLTRB(18, 6, 18, 24),
                      children: [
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
                                  const Text('LISTENING RECAP', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                                  Text(
                                    stats['top_artist'] != null ? 'Top: ${stats['top_artist']['artist']}' : '—',
                                    style: const TextStyle(fontSize: 12, color: Color(0xFF38BDF8), fontWeight: FontWeight.w600),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 12),
                              Row(
                                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                children: [
                                  _recapStat(AppFormatters.fmtSec(stats['today_seconds'] as int?), 'Today'),
                                  _recapStat(AppFormatters.fmtSec(stats['week_seconds'] as int?), '7 Days'),
                                  _recapStat(AppFormatters.fmtSec(stats['all_time_seconds'] as int?), 'All Time'),
                                ],
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text('Speed dial', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: widget.mutedFg)),
                        const SizedBox(height: 10),
                        GridView.builder(
                          shrinkWrap: true,
                          physics: const NeverScrollableScrollPhysics(),
                          itemCount: quickPicks.length,
                          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: MediaQuery.sizeOf(context).width >= 900 ? 6 : 3,
                            mainAxisSpacing: 8,
                            crossAxisSpacing: 8,
                          ),
                          itemBuilder: (_, idx) {
                            final t = quickPicks[idx] as Map<String, dynamic>;
                            return GestureDetector(
                              onTap: () => widget.audio.playFromQueue(t, quickPicks),
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(14),
                                child: Stack(
                                  fit: StackFit.expand,
                                  children: [
                                    Image.network(
                                      widget.api.musicCoverUrl(t['id'] as int),
                                      fit: BoxFit.cover,
                                      errorBuilder: (_, _, _) => Container(
                                        color: widget.mutedBg,
                                        child: const Icon(Icons.music_note, color: Colors.white38),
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
                                          style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w600),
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
                            Text('Songs on repeat', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: widget.mutedFg)),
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
                              ? Center(child: Text('Play songs to build Repeat stats', style: TextStyle(color: widget.mutedFg)))
                              : ListView.builder(
                                  scrollDirection: Axis.horizontal,
                                  itemCount: onRepeat.length,
                                  itemBuilder: (_, idx) {
                                    final t = onRepeat[idx] as Map<String, dynamic>;
                                    return GestureDetector(
                                      onTap: () => widget.audio.playFromQueue(t, onRepeat),
                                      child: Container(
                                        width: 130,
                                        margin: const EdgeInsets.only(right: 10),
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            ClipRRect(
                                              borderRadius: BorderRadius.circular(14),
                                              child: Image.network(
                                                widget.api.musicCoverUrl(t['id'] as int),
                                                width: 130,
                                                height: 130,
                                                fit: BoxFit.cover,
                                                errorBuilder: (_, _, _) => Container(
                                                  width: 130,
                                                  height: 130,
                                                  color: widget.mutedBg,
                                                  child: const Icon(Icons.music_note, color: Colors.white38),
                                                ),
                                              ),
                                            ),
                                            const SizedBox(height: 6),
                                            Text(t['title'] as String, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                                            Text('${t['plays']} plays', style: TextStyle(fontSize: 11, color: widget.mutedFg)),
                                          ],
                                        ),
                                      ),
                                    );
                                  },
                                ),
                        ),
                      ],
                    )
                  : _ytmSub == 'library'
                      ? _buildMusicLibraryView()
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
    final isCurrent = widget.audio.currentTrack?['id'] == tid;
    final isSelected = selectedIds?.contains(tid) ?? false;
    final dur = AppFormatters.fmtTrackDur(t['duration']);
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 2),
      selected: isSelected,
      selectedTileColor: const Color(0xFF38BDF8).withValues(alpha: 0.14),
      leading: Stack(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: Image.network(
              widget.api.musicCoverUrl(tid),
              width: 48,
              height: 48,
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => Container(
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
                isSelected ? Icons.check_circle : Icons.radio_button_unchecked,
                size: 18,
                color: isSelected ? const Color(0xFF38BDF8) : Colors.white,
              ),
            ),
        ],
      ),
      title: Text(
        t['title'] as String? ?? '',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontWeight: FontWeight.w600,
          fontSize: 14,
          color: isCurrent ? const Color(0xFF38BDF8) : null,
        ),
      ),
      subtitle: Text(
        '${t['artist'] ?? 'Unknown'} • ${t['album'] ?? 'Local'}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 12, color: widget.mutedFg),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (dur.isNotEmpty)
            Text(dur, style: TextStyle(fontSize: 12, color: widget.mutedFg, fontFeatures: const [FontFeature.tabularFigures()])),
          PopupMenuButton<String>(
            icon: Icon(Icons.more_vert, size: 18, color: widget.mutedFg),
            onSelected: (v) async {
              if (v == 'play_next') {
                if (widget.audio.queue.isEmpty) {
                  widget.audio.playFromQueue(t, queueList);
                } else {
                  widget.audio.queue.insert((widget.audio.currentIndex + 1).clamp(0, widget.audio.queue.length), Map<String, dynamic>.from(t));
                  widget.onShowSnack('Added to Play Next');
                }
              } else if (v == 'add_queue') {
                if (widget.audio.queue.isEmpty) {
                  widget.audio.playFromQueue(t, queueList);
                } else {
                  widget.audio.queue.add(Map<String, dynamic>.from(t));
                  widget.onShowSnack('Added to queue');
                }
              } else if (v == 'add_pl') {
                await _showAddToPlaylistDialog(tid);
              } else if (v == 'remove_pl' && playlistId != null) {
                await widget.api.removeFromPlaylist(playlistId, tid);
                await widget.onLoadPlaylists();
                if (mounted) {
                  setState(() {
                    final updated = widget.playlists.cast<Map<String, dynamic>?>().firstWhere(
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
                await Clipboard.setData(ClipboardData(text: '${t['title']} - ${t['artist']}'));
                widget.onShowSnack('Track info copied');
              } else if (v == 'pin') {
                widget.onShowSnack('Pinned "${t['title']}"');
              }
            },
            itemBuilder: (_) => [
              const PopupMenuItem(value: 'play_next', child: ListTile(dense: true, leading: Icon(Icons.playlist_play), title: Text('Play next'))),
              const PopupMenuItem(value: 'add_queue', child: ListTile(dense: true, leading: Icon(Icons.queue_music), title: Text('Add to queue'))),
              const PopupMenuItem(value: 'add_pl', child: ListTile(dense: true, leading: Icon(Icons.playlist_add), title: Text('Save to playlist'))),
              if (playlistId != null)
                const PopupMenuItem(value: 'remove_pl', child: ListTile(dense: true, leading: Icon(Icons.delete_outline, color: Colors.redAccent), title: Text('Remove from playlist'))),
              const PopupMenuItem(value: 'go_album', child: ListTile(dense: true, leading: Icon(Icons.album_outlined), title: Text('Go to album'))),
              const PopupMenuItem(value: 'go_artist', child: ListTile(dense: true, leading: Icon(Icons.person_outline), title: Text('Go to artist'))),
              const PopupMenuItem(value: 'share', child: ListTile(dense: true, leading: Icon(Icons.share_outlined), title: Text('Share'))),
              const PopupMenuItem(value: 'pin', child: ListTile(dense: true, leading: Icon(Icons.push_pin_outlined), title: Text('Pin to Listen again'))),
            ],
          ),
        ],
      ),
      onLongPress: onToggleSelect,
      onTap: selecting ? onToggleSelect : () => widget.audio.playFromQueue(t, queueList),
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
            const ListTile(title: Text('Add to playlist', style: TextStyle(fontWeight: FontWeight.w700))),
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

  Widget _buildMusicLibraryView() {
    final sorted = AppFormatters.sortedTracks(widget.musicLibrary, _librarySort);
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
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
            ),
            onChanged: (v) {
              _musicQuery = v;
              widget.onLoadMusicLibrary(v);
            },
          ),
        ),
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
                    Text('Sort (${_librarySort.toUpperCase()})', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                  ],
                ),
              ),
              const Spacer(),
              Text('${sorted.length} tracks', style: TextStyle(fontSize: 12, color: widget.mutedFg)),
            ],
          ),
        ),
        if (_selectingLibraryTracks)
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 2, 18, 4),
            child: Row(
              children: [
                Text('${_selectedLibraryTrackIds.length} selected', style: const TextStyle(fontWeight: FontWeight.w600)),
                const Spacer(),
                TextButton(
                  onPressed: () {
                    setState(() {
                      if (_selectedLibraryTrackIds.length == sorted.length) {
                        _selectedLibraryTrackIds.clear();
                        _selectingLibraryTracks = false;
                      } else {
                        _selectedLibraryTrackIds.addAll(sorted.map((e) => e['id'] as int));
                      }
                    });
                  },
                  child: Text(_selectedLibraryTrackIds.length == sorted.length ? 'Clear' : 'All'),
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
                              content: TextField(controller: nameCtrl, decoration: const InputDecoration(hintText: 'Playlist name')),
                              actions: [
                                TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
                                FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save')),
                              ],
                            ),
                          );
                          if (ok == true && nameCtrl.text.trim().isNotEmpty) {
                            await widget.api.createPlaylist(nameCtrl.text.trim(), _selectedLibraryTrackIds.toList());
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
          child: sorted.isEmpty
              ? Center(child: Text('No songs found', style: TextStyle(color: widget.mutedFg)))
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
                          if (_selectedLibraryTrackIds.isEmpty) _selectingLibraryTracks = false;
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
                    Text('${_selectedPlaylistIds.length} selected', style: const TextStyle(fontWeight: FontWeight.w600)),
                    const Spacer(),
                    TextButton(
                      onPressed: () {
                        setState(() {
                          if (_selectedPlaylistIds.length == widget.playlists.length) {
                            _selectedPlaylistIds.clear();
                            _selectingPlaylists = false;
                          } else {
                            _selectedPlaylistIds.addAll(widget.playlists.map((p) => p['id'] as int));
                          }
                        });
                      },
                      child: Text(_selectedPlaylistIds.length == widget.playlists.length ? 'Clear' : 'All'),
                    ),
                    TextButton(
                      onPressed: () => setState(() {
                        _selectingPlaylists = false;
                        _selectedPlaylistIds.clear();
                      }),
                      child: const Text('Cancel'),
                    ),
                    FilledButton.icon(
                      style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
                      onPressed: _selectedPlaylistIds.isEmpty
                          ? null
                          : () async {
                              await widget.api.deletePlaylists(_selectedPlaylistIds.toList());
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
                    Text('Your playlists', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: widget.mutedFg)),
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
              ? Center(child: Text('No playlists yet', style: TextStyle(color: widget.mutedFg)))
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
                          if (_selectedPlaylistIds.isEmpty) _selectingPlaylists = false;
                        } else {
                          _selectingPlaylists = true;
                          _selectedPlaylistIds.add(plId);
                        }
                      });
                    }

                    return ListTile(
                      selected: isSelected,
                      selectedTileColor: const Color(0xFF38BDF8).withValues(alpha: 0.14),
                      leading: Stack(
                        children: [
                          _buildPlaylistCollage(tracks, size: 48, radius: 8),
                          if (_selectingPlaylists)
                            Positioned(
                              right: 2,
                              top: 2,
                              child: Icon(
                                isSelected ? Icons.check_circle : Icons.radio_button_unchecked,
                                size: 18,
                                color: isSelected ? const Color(0xFF38BDF8) : Colors.white,
                              ),
                            ),
                        ],
                      ),
                      title: Text(pl['name'] as String, style: const TextStyle(fontWeight: FontWeight.w600)),
                      subtitle: Text('${pl['track_count']} track(s)${durStr.isNotEmpty ? ' • $durStr' : ''}'),
                      trailing: PopupMenuButton<String>(
                        icon: Icon(Icons.more_vert, size: 18, color: widget.mutedFg),
                        onSelected: (v) async {
                          if (v == 'play' && tracks.isNotEmpty) {
                            widget.audio.playFromQueue(tracks.first as Map<String, dynamic>, tracks);
                          } else if (v == 'shuffle' && tracks.isNotEmpty) {
                            final s = List<dynamic>.from(tracks)..shuffle();
                            widget.audio.playFromQueue(s.first as Map<String, dynamic>, s);
                          } else if (v == 'delete') {
                            await widget.api.deletePlaylist(plId);
                            await widget.onLoadPlaylists();
                            widget.onShowSnack('Deleted "${pl['name']}"');
                          }
                        },
                        itemBuilder: (_) => const [
                          PopupMenuItem(value: 'play', child: Text('Play')),
                          PopupMenuItem(value: 'shuffle', child: Text('Shuffle play')),
                          PopupMenuItem(value: 'delete', child: Text('Delete playlist')),
                        ],
                      ),
                      onLongPress: togglePl,
                      onTap: _selectingPlaylists ? togglePl : () => setState(() => _activePlaylist = pl),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildPlaylistCollage(List<dynamic> tracks, {double size = 168, double radius = 14}) {
    final covers = tracks.take(4).map((t) => (t['id'] as int?) ?? 0).where((id) => id > 0).toList();
    if (covers.isEmpty) {
      return Container(
        width: size,
        height: size,
        decoration: BoxDecoration(color: widget.mutedBg, borderRadius: BorderRadius.circular(radius)),
        child: Icon(Icons.queue_music, size: size * 0.4, color: Colors.white54),
      );
    }
    if (covers.length < 4) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: Image.network(
          widget.api.musicCoverUrl(covers.first),
          width: size,
          height: size,
          fit: BoxFit.cover,
          errorBuilder: (_, _, _) => Container(width: size, height: size, color: widget.mutedBg),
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
            return Image.network(
              widget.api.musicCoverUrl(id),
              width: half,
              height: half,
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => Container(width: half, height: half, color: widget.mutedBg),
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
          .where((t) =>
              (t['title'] ?? '').toString().toLowerCase().contains(ql) ||
              (t['artist'] ?? '').toString().toLowerCase().contains(ql))
          .toList();
    }
    final durStr = AppFormatters.fmtTotalPlaylistDur(rawTracks);
    final isPlayingThis = widget.audio.isPlaying &&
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
                Text('${_selectedPlaylistTrackIds.length} selected', style: const TextStyle(fontWeight: FontWeight.w600)),
                TextButton(
                  onPressed: () => setState(() {
                    _selectingPlaylistTracks = false;
                    _selectedPlaylistTrackIds.clear();
                  }),
                  child: const Text('Cancel'),
                ),
                FilledButton.icon(
                  style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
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
                              _activePlaylist = widget.playlists.cast<Map<String, dynamic>?>().firstWhere(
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
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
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
                    decoration: const BoxDecoration(color: Colors.white, shape: BoxShape.circle),
                    child: const Icon(Icons.edit_outlined, size: 18, color: Colors.black),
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
                  widget.audio.playFromQueue(shuffled.first as Map<String, dynamic>, shuffled);
                },
              ),
            ),
            const SizedBox(width: 22),
            GestureDetector(
              onTap: () {
                if (isPlayingThis) {
                  widget.audio.togglePlay();
                } else if (tracks.isNotEmpty) {
                  widget.audio.playFromQueue(tracks.first as Map<String, dynamic>, tracks);
                }
              },
              child: Container(
                width: 60,
                height: 60,
                decoration: const BoxDecoration(color: Colors.white, shape: BoxShape.circle),
                child: Icon(
                  isPlayingThis ? Icons.pause : Icons.play_arrow,
                  size: 32,
                  color: Colors.black,
                ),
              ),
            ),
            const SizedBox(width: 22),
            CircleAvatar(
              radius: 22,
              backgroundColor: widget.mutedBg,
              child: PopupMenuButton<String>(
                icon: const Icon(Icons.more_vert, size: 20),
                onSelected: (v) async {
                  if (v == 'shuffle' && tracks.isNotEmpty) {
                    final s = List<dynamic>.from(tracks)..shuffle();
                    widget.audio.playFromQueue(s.first as Map<String, dynamic>, s);
                  } else if (v == 'find') {
                    setState(() => _findingInPlaylist = !_findingInPlaylist);
                  } else if (v == 'play_next' && tracks.isNotEmpty) {
                    for (final t in tracks.reversed) {
                      widget.audio.queue.insert((widget.audio.currentIndex + 1).clamp(0, widget.audio.queue.length), Map<String, dynamic>.from(t as Map));
                    }
                    widget.onShowSnack('Queued playlist next');
                  } else if (v == 'add_queue' && tracks.isNotEmpty) {
                    for (final t in tracks) {
                      widget.audio.queue.add(Map<String, dynamic>.from(t as Map));
                    }
                    widget.onShowSnack('Added playlist to queue');
                  } else if (v == 'save_pl' && tracks.isNotEmpty) {
                    final nameCtrl = TextEditingController();
                    final ok = await showDialog<bool>(
                      context: context,
                      builder: (ctx) => AlertDialog(
                        title: const Text('Save to Playlist'),
                        content: TextField(controller: nameCtrl, decoration: const InputDecoration(hintText: 'Playlist name')),
                        actions: [
                          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
                          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save')),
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
                    await Clipboard.setData(ClipboardData(text: '${pl['name']} (${rawTracks.length} tracks)'));
                    widget.onShowSnack('Playlist info copied');
                  } else if (v == 'delete') {
                    await widget.api.deletePlaylist(plId);
                    await widget.onLoadPlaylists();
                    if (mounted) {
                      setState(() => _activePlaylist = null);
                      widget.onShowSnack('Deleted "${pl['name']}"');
                    }
                  } else if (v == 'pin') {
                    widget.onShowSnack('Pinned "${pl['name']}" to Listen again');
                  }
                },
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'shuffle', child: ListTile(dense: true, leading: Icon(Icons.shuffle), title: Text('Shuffle play'))),
                  PopupMenuItem(value: 'find', child: ListTile(dense: true, leading: Icon(Icons.search), title: Text('Find in playlist'))),
                  PopupMenuItem(value: 'play_next', child: ListTile(dense: true, leading: Icon(Icons.playlist_play), title: Text('Play next'))),
                  PopupMenuItem(value: 'add_queue', child: ListTile(dense: true, leading: Icon(Icons.queue_music), title: Text('Add to queue'))),
                  PopupMenuItem(value: 'save_pl', child: ListTile(dense: true, leading: Icon(Icons.playlist_add), title: Text('Save to playlist'))),
                  PopupMenuItem(value: 'share', child: ListTile(dense: true, leading: Icon(Icons.share_outlined), title: Text('Share'))),
                  PopupMenuItem(value: 'delete', child: ListTile(dense: true, leading: Icon(Icons.delete_outline, color: Colors.redAccent), title: Text('Delete playlist'))),
                  PopupMenuItem(value: 'pin', child: ListTile(dense: true, leading: Icon(Icons.push_pin_outlined), title: Text('Pin to Listen again'))),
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
                    Text('Sort', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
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
                if (_selectedPlaylistTrackIds.isEmpty) _selectingPlaylistTracks = false;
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
        Text(val, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
        Text(lbl, style: TextStyle(fontSize: 11, color: widget.mutedFg)),
      ],
    );
  }
}
