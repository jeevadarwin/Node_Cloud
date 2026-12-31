import sqlite3
import threading
import uuid
from pathlib import Path

from backend.core.config import DB_PATH, DRIVES
from books import init_books_db

_db_lock = threading.Lock()


def sql_path_prefix_clause(column: str, prefix: str, include_self: bool = True) -> tuple[str, tuple[str, ...]]:
    """Build a wildcard-safe SQLite predicate matching `prefix` and/or descendants under `prefix/`."""
    clean = (prefix or "").replace("\\", "/").strip("/")
    slash_prefix = f"{clean}/" if clean else ""
    if include_self:
        return (
            f"({column} = ? OR substr({column}, 1, length(?)) = ?)",
            (clean, slash_prefix, slash_prefix),
        )
    return (
        f"substr({column}, 1, length(?)) = ?",
        (slash_prefix, slash_prefix),
    )


def get_db() -> sqlite3.Connection:
    conn = sqlite3.connect(DB_PATH, check_same_thread=False, timeout=10.0)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA busy_timeout=5000;")
    try:
        conn.execute("PRAGMA journal_mode=WAL;")
    except sqlite3.OperationalError:
        pass
    return conn


def init_db() -> None:
    with _db_lock:
        conn = get_db()
        try:
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS profiles (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    name TEXT NOT NULL,
                    slug TEXT NOT NULL UNIQUE,
                    avatar_color TEXT NOT NULL DEFAULT '#4F46E5',
                    is_owner INTEGER NOT NULL DEFAULT 0,
                    photo_scope TEXT NOT NULL DEFAULT 'all',
                    allowed_drives_json TEXT DEFAULT NULL,
                    created_at TEXT NOT NULL
                )
                """
            )
            conn.execute(
                """
                INSERT OR IGNORE INTO profiles
                (id, name, slug, avatar_color, is_owner, photo_scope, allowed_drives_json, created_at)
                VALUES (1, 'Owner', 'owner', '#4F46E5', 1, 'all', NULL, datetime('now'))
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS media (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    drive TEXT NOT NULL,
                    rel_path TEXT NOT NULL,
                    filename TEXT NOT NULL,
                    media_type TEXT NOT NULL,
                    taken_at TEXT NOT NULL,
                    width INTEGER DEFAULT 0,
                    height INTEGER DEFAULT 0,
                    file_size INTEGER DEFAULT 0,
                    hash TEXT NOT NULL,
                    latitude REAL DEFAULT NULL,
                    longitude REAL DEFAULT NULL,
                    UNIQUE(drive, rel_path)
                )
                """
            )
            cols = {r["name"] for r in conn.execute("PRAGMA table_info(media)").fetchall()}
            if "latitude" not in cols:
                conn.execute("ALTER TABLE media ADD COLUMN latitude REAL DEFAULT NULL")
            if "longitude" not in cols:
                conn.execute("ALTER TABLE media ADD COLUMN longitude REAL DEFAULT NULL")
            if "is_favorite" not in cols:
                conn.execute("ALTER TABLE media ADD COLUMN is_favorite INTEGER NOT NULL DEFAULT 0")
            if "is_archived" not in cols:
                conn.execute("ALTER TABLE media ADD COLUMN is_archived INTEGER NOT NULL DEFAULT 0")
            if "camera_model" not in cols:
                conn.execute("ALTER TABLE media ADD COLUMN camera_model TEXT DEFAULT ''")
            if "exif_json" not in cols:
                conn.execute("ALTER TABLE media ADD COLUMN exif_json TEXT DEFAULT ''")
            if "dhash" not in cols:
                conn.execute("ALTER TABLE media ADD COLUMN dhash TEXT DEFAULT ''")
            if "owner_profile_id" not in cols:
                conn.execute("ALTER TABLE media ADD COLUMN owner_profile_id INTEGER NOT NULL DEFAULT 1")
            if "indexed_at" not in cols:
                conn.execute("ALTER TABLE media ADD COLUMN indexed_at TEXT NOT NULL DEFAULT ''")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_media_hash ON media(hash)")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_media_taken ON media(taken_at DESC)")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_media_fav_arch ON media(is_archived, is_favorite)")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_media_owner ON media(owner_profile_id)")
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS media_user_state (
                    profile_id INTEGER NOT NULL,
                    media_id INTEGER NOT NULL,
                    is_favorite INTEGER NOT NULL DEFAULT 0,
                    is_archived INTEGER NOT NULL DEFAULT 0,
                    updated_at TEXT NOT NULL DEFAULT '',
                    PRIMARY KEY (profile_id, media_id)
                )
                """
            )
            conn.execute(
                """
                INSERT OR IGNORE INTO media_user_state (profile_id, media_id, is_favorite, is_archived, updated_at)
                SELECT 1, id, COALESCE(is_favorite, 0), COALESCE(is_archived, 0), datetime('now')
                FROM media
                WHERE COALESCE(is_favorite, 0) = 1 OR COALESCE(is_archived, 0) = 1
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS photo_albums (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    profile_id INTEGER NOT NULL DEFAULT 1,
                    name TEXT NOT NULL,
                    cover_media_id INTEGER DEFAULT NULL,
                    created_at TEXT NOT NULL
                )
                """
            )
            pa_cols = {r["name"] for r in conn.execute("PRAGMA table_info(photo_albums)").fetchall()}
            if "profile_id" not in pa_cols:
                conn.execute("ALTER TABLE photo_albums ADD COLUMN profile_id INTEGER NOT NULL DEFAULT 1")
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS photo_album_items (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    album_id INTEGER NOT NULL,
                    media_id INTEGER NOT NULL,
                    added_at TEXT NOT NULL,
                    UNIQUE(album_id, media_id)
                )
                """
            )
            conn.execute("CREATE INDEX IF NOT EXISTS idx_album_items_album ON photo_album_items(album_id)")

            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS tracks (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    drive TEXT NOT NULL,
                    rel_path TEXT NOT NULL,
                    filename TEXT NOT NULL,
                    title TEXT NOT NULL,
                    artist TEXT DEFAULT 'Unknown Artist',
                    album TEXT DEFAULT 'Unknown Album',
                    duration REAL DEFAULT 0,
                    file_size INTEGER DEFAULT 0,
                    has_cover INTEGER DEFAULT 0,
                    lrc_path TEXT DEFAULT '',
                    added_at TEXT NOT NULL,
                    UNIQUE(drive, rel_path)
                )
                """
            )
            tr_cols = {r["name"] for r in conn.execute("PRAGMA table_info(tracks)").fetchall()}
            if "track_uid" not in tr_cols:
                conn.execute("ALTER TABLE tracks ADD COLUMN track_uid TEXT DEFAULT ''")
            if "file_hash" not in tr_cols:
                conn.execute("ALTER TABLE tracks ADD COLUMN file_hash TEXT DEFAULT ''")
            if "genre" not in tr_cols:
                conn.execute("ALTER TABLE tracks ADD COLUMN genre TEXT DEFAULT ''")
            if "album_artist" not in tr_cols:
                conn.execute("ALTER TABLE tracks ADD COLUMN album_artist TEXT DEFAULT ''")
            if "year" not in tr_cols:
                conn.execute("ALTER TABLE tracks ADD COLUMN year INTEGER DEFAULT NULL")
            if "track_number" not in tr_cols:
                conn.execute("ALTER TABLE tracks ADD COLUMN track_number INTEGER DEFAULT NULL")
            if "replay_gain_db" not in tr_cols:
                conn.execute("ALTER TABLE tracks ADD COLUMN replay_gain_db REAL DEFAULT NULL")
            if "lyrics_offset_ms" not in tr_cols:
                conn.execute("ALTER TABLE tracks ADD COLUMN lyrics_offset_ms INTEGER NOT NULL DEFAULT 0")
            if "source_video_id" not in tr_cols:
                conn.execute("ALTER TABLE tracks ADD COLUMN source_video_id TEXT DEFAULT ''")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_tracks_file_hash ON tracks(file_hash)")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_tracks_uid ON tracks(track_uid)")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_tracks_source_video_id ON tracks(source_video_id)")
            missing_uids = conn.execute("SELECT id FROM tracks WHERE COALESCE(track_uid, '') = ''").fetchall()
            if missing_uids:
                conn.executemany(
                    "UPDATE tracks SET track_uid = ? WHERE id = ?",
                    [(str(uuid.uuid4()), r["id"]) for r in missing_uids],
                )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS play_logs (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    track_id INTEGER NOT NULL,
                    seconds_listened INTEGER NOT NULL,
                    completed INTEGER DEFAULT 0,
                    played_at TEXT NOT NULL,
                    track_key TEXT DEFAULT '',
                    title TEXT DEFAULT '',
                    artist TEXT DEFAULT ''
                )
                """
            )
            conn.execute("CREATE INDEX IF NOT EXISTS idx_play_logs_track ON play_logs(track_id)")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_play_logs_date ON play_logs(played_at)")
            plog_cols = {r["name"] for r in conn.execute("PRAGMA table_info(play_logs)").fetchall()}
            if "track_key" not in plog_cols:
                conn.execute("ALTER TABLE play_logs ADD COLUMN track_key TEXT DEFAULT ''")
            if "title" not in plog_cols:
                conn.execute("ALTER TABLE play_logs ADD COLUMN title TEXT DEFAULT ''")
            if "artist" not in plog_cols:
                conn.execute("ALTER TABLE play_logs ADD COLUMN artist TEXT DEFAULT ''")
            if "profile_id" not in plog_cols:
                conn.execute("ALTER TABLE play_logs ADD COLUMN profile_id INTEGER NOT NULL DEFAULT 1")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_play_logs_key ON play_logs(track_key)")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_play_logs_profile_date ON play_logs(profile_id, played_at)")
            conn.execute(
                """
                UPDATE play_logs
                SET track_key = COALESCE((SELECT LOWER(TRIM(t.title)) || '||' || LOWER(TRIM(t.artist)) FROM tracks t WHERE t.id = play_logs.track_id), track_key),
                    title = COALESCE((SELECT t.title FROM tracks t WHERE t.id = play_logs.track_id), title),
                    artist = COALESCE((SELECT t.artist FROM tracks t WHERE t.id = play_logs.track_id), artist)
                WHERE track_key = '' OR track_key IS NULL
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS playlists (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    profile_id INTEGER NOT NULL DEFAULT 1,
                    name TEXT NOT NULL,
                    created_at TEXT NOT NULL
                )
                """
            )
            pl_cols = {r["name"] for r in conn.execute("PRAGMA table_info(playlists)").fetchall()}
            if "profile_id" not in pl_cols:
                conn.execute("ALTER TABLE playlists ADD COLUMN profile_id INTEGER NOT NULL DEFAULT 1")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_playlists_profile ON playlists(profile_id, id)")
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS track_favorites (
                    profile_id INTEGER NOT NULL,
                    track_id INTEGER NOT NULL,
                    created_at TEXT NOT NULL,
                    PRIMARY KEY (profile_id, track_id)
                )
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS playlist_tracks (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    playlist_id INTEGER NOT NULL,
                    track_id INTEGER NOT NULL,
                    position INTEGER DEFAULT 0
                )
                """
            )
            pt_cols = {r["name"] for r in conn.execute("PRAGMA table_info(playlist_tracks)").fetchall()}
            if "track_uid" not in pt_cols:
                conn.execute("ALTER TABLE playlist_tracks ADD COLUMN track_uid TEXT DEFAULT ''")
            if "file_hash" not in pt_cols:
                conn.execute("ALTER TABLE playlist_tracks ADD COLUMN file_hash TEXT DEFAULT ''")
            if "fallback_title" not in pt_cols:
                conn.execute("ALTER TABLE playlist_tracks ADD COLUMN fallback_title TEXT DEFAULT ''")
            if "fallback_artist" not in pt_cols:
                conn.execute("ALTER TABLE playlist_tracks ADD COLUMN fallback_artist TEXT DEFAULT ''")
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS playback_sessions (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    profile_id INTEGER NOT NULL DEFAULT 1,
                    device_id INTEGER DEFAULT NULL,
                    device_name TEXT NOT NULL DEFAULT '',
                    track_id INTEGER NOT NULL,
                    track_uid TEXT DEFAULT '',
                    queue_track_ids_json TEXT DEFAULT '[]',
                    current_index INTEGER DEFAULT 0,
                    position_ms INTEGER DEFAULT 0,
                    is_playing INTEGER DEFAULT 0,
                    updated_at TEXT NOT NULL
                )
                """
            )
            ps_cols = {r["name"] for r in conn.execute("PRAGMA table_info(playback_sessions)").fetchall()}
            if "profile_id" not in ps_cols:
                conn.execute("ALTER TABLE playback_sessions ADD COLUMN profile_id INTEGER NOT NULL DEFAULT 1")
            conn.execute(
                "DELETE FROM media WHERE LOWER(rel_path) LIKE 'music/%' OR LOWER(rel_path) LIKE '%/music/%'"
            )
            pl_rows = conn.execute("SELECT id, profile_id, name FROM playlists ORDER BY id ASC").fetchall()
            seen_names: dict[tuple[int, str], int] = {}
            for pr in pl_rows:
                key = (int(pr["profile_id"] or 1), (pr["name"] or "").strip().lower())
                if not key[1]:
                    continue
                if key not in seen_names:
                    seen_names[key] = pr["id"]
                else:
                    keep_id = seen_names[key]
                    dup_id = pr["id"]
                    dup_tracks = conn.execute(
                        "SELECT track_id FROM playlist_tracks WHERE playlist_id = ? ORDER BY position ASC, id ASC",
                        (dup_id,),
                    ).fetchall()
                    existing_tids = {
                        r["track_id"]
                        for r in conn.execute("SELECT track_id FROM playlist_tracks WHERE playlist_id = ?", (keep_id,)).fetchall()
                    }
                    pos_row = conn.execute(
                        "SELECT COALESCE(MAX(position), -1) + 1 AS next_pos FROM playlist_tracks WHERE playlist_id = ?",
                        (keep_id,),
                    ).fetchone()
                    next_pos = pos_row["next_pos"]
                    for dt in dup_tracks:
                        if dt["track_id"] not in existing_tids:
                            conn.execute(
                                "INSERT INTO playlist_tracks (playlist_id, track_id, position) VALUES (?, ?, ?)",
                                (keep_id, dt["track_id"], next_pos),
                            )
                            existing_tids.add(dt["track_id"])
                            next_pos += 1
                    conn.execute("DELETE FROM playlist_tracks WHERE playlist_id = ?", (dup_id,))
                    conn.execute("DELETE FROM playlists WHERE id = ?", (dup_id,))
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS videos (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    drive TEXT NOT NULL,
                    rel_path TEXT NOT NULL,
                    title TEXT NOT NULL,
                    file_path TEXT NOT NULL,
                    folder_category TEXT NOT NULL,
                    size_bytes INTEGER DEFAULT 0,
                    duration REAL DEFAULT 0,
                    resolution TEXT DEFAULT '',
                    codec TEXT DEFAULT '',
                    thumbnail_path TEXT DEFAULT '',
                    added_at TEXT NOT NULL,
                    last_played_at TEXT DEFAULT '',
                    resume_position_seconds REAL DEFAULT 0,
                    is_completed INTEGER DEFAULT 0,
                    watch_count INTEGER DEFAULT 0,
                    UNIQUE(drive, rel_path)
                )
                """
            )
            vid_cols = {r["name"] for r in conn.execute("PRAGMA table_info(videos)").fetchall()}
            if "audio_codec" not in vid_cols:
                conn.execute("ALTER TABLE videos ADD COLUMN audio_codec TEXT DEFAULT ''")
            if "container" not in vid_cols:
                conn.execute("ALTER TABLE videos ADD COLUMN container TEXT DEFAULT ''")
            if "subtitle_tracks_json" not in vid_cols:
                conn.execute("ALTER TABLE videos ADD COLUMN subtitle_tracks_json TEXT DEFAULT '[]'")
            if "series_name" not in vid_cols:
                conn.execute("ALTER TABLE videos ADD COLUMN series_name TEXT DEFAULT ''")
            if "season_number" not in vid_cols:
                conn.execute("ALTER TABLE videos ADD COLUMN season_number INTEGER")
            if "episode_number" not in vid_cols:
                conn.execute("ALTER TABLE videos ADD COLUMN episode_number INTEGER")
            if "episode_title" not in vid_cols:
                conn.execute("ALTER TABLE videos ADD COLUMN episode_title TEXT DEFAULT ''")
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS video_progress (
                    profile_id INTEGER NOT NULL,
                    video_id INTEGER NOT NULL,
                    resume_position_seconds REAL NOT NULL DEFAULT 0,
                    completed INTEGER NOT NULL DEFAULT 0,
                    updated_at TEXT NOT NULL DEFAULT '',
                    PRIMARY KEY (profile_id, video_id)
                )
                """
            )
            conn.execute(
                """
                INSERT OR IGNORE INTO video_progress (profile_id, video_id, resume_position_seconds, completed, updated_at)
                SELECT 1, id, COALESCE(resume_position_seconds, 0), COALESCE(is_completed, 0),
                       CASE WHEN COALESCE(last_played_at, '') != '' THEN last_played_at ELSE datetime('now') END
                FROM videos
                WHERE COALESCE(resume_position_seconds, 0) > 0 OR COALESCE(is_completed, 0) = 1
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS trash_items (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    profile_id INTEGER NOT NULL DEFAULT 1,
                    original_drive TEXT NOT NULL,
                    original_rel_path TEXT NOT NULL,
                    trash_path TEXT NOT NULL,
                    item_type TEXT NOT NULL,
                    size_bytes INTEGER DEFAULT 0,
                    deleted_at TEXT NOT NULL,
                    expires_at TEXT NOT NULL,
                    status TEXT NOT NULL DEFAULT 'active',
                    metadata_json TEXT
                )
                """
            )
            trash_cols = {r["name"] for r in conn.execute("PRAGMA table_info(trash_items)").fetchall()}
            if "status" not in trash_cols:
                conn.execute("ALTER TABLE trash_items ADD COLUMN status TEXT NOT NULL DEFAULT 'active'")
            if "metadata_json" not in trash_cols:
                conn.execute("ALTER TABLE trash_items ADD COLUMN metadata_json TEXT")
            if "profile_id" not in trash_cols:
                conn.execute("ALTER TABLE trash_items ADD COLUMN profile_id INTEGER NOT NULL DEFAULT 1")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_trash_expires ON trash_items(expires_at)")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_trash_status ON trash_items(status)")
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS authorized_devices (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    device_name TEXT NOT NULL,
                    token_hash TEXT NOT NULL UNIQUE,
                    role TEXT NOT NULL DEFAULT 'admin',
                    created_at TEXT NOT NULL,
                    expires_at TEXT DEFAULT NULL,
                    last_seen_at TEXT DEFAULT '',
                    last_ip TEXT DEFAULT '',
                    last_user_agent TEXT DEFAULT '',
                    previous_token_hash TEXT DEFAULT '',
                    previous_token_expires_at TEXT DEFAULT '',
                    revoked INTEGER DEFAULT 0
                )
                """
            )
            dev_cols = {r["name"] for r in conn.execute("PRAGMA table_info(authorized_devices)").fetchall()}
            if "role" not in dev_cols:
                conn.execute("ALTER TABLE authorized_devices ADD COLUMN role TEXT NOT NULL DEFAULT 'admin'")
            if "expires_at" not in dev_cols:
                conn.execute("ALTER TABLE authorized_devices ADD COLUMN expires_at TEXT DEFAULT NULL")
            if "last_ip" not in dev_cols:
                conn.execute("ALTER TABLE authorized_devices ADD COLUMN last_ip TEXT DEFAULT ''")
            if "last_user_agent" not in dev_cols:
                conn.execute("ALTER TABLE authorized_devices ADD COLUMN last_user_agent TEXT DEFAULT ''")
            if "previous_token_hash" not in dev_cols:
                conn.execute("ALTER TABLE authorized_devices ADD COLUMN previous_token_hash TEXT DEFAULT ''")
            if "previous_token_expires_at" not in dev_cols:
                conn.execute("ALTER TABLE authorized_devices ADD COLUMN previous_token_expires_at TEXT DEFAULT ''")
            if "profile_id" not in dev_cols:
                conn.execute("ALTER TABLE authorized_devices ADD COLUMN profile_id INTEGER NOT NULL DEFAULT 1")
            if "public_key_pem" not in dev_cols:
                conn.execute("ALTER TABLE authorized_devices ADD COLUMN public_key_pem TEXT DEFAULT NULL")
            if "key_fingerprint" not in dev_cols:
                conn.execute("ALTER TABLE authorized_devices ADD COLUMN key_fingerprint TEXT DEFAULT NULL")
            if "require_signature" not in dev_cols:
                conn.execute("ALTER TABLE authorized_devices ADD COLUMN require_signature INTEGER NOT NULL DEFAULT 0")
            if "client_cert_serial" not in dev_cols:
                conn.execute("ALTER TABLE authorized_devices ADD COLUMN client_cert_serial TEXT DEFAULT NULL")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_auth_devices_hash ON authorized_devices(token_hash)")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_auth_devices_prev_hash ON authorized_devices(previous_token_hash)")

            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS audit_logs (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    created_at TEXT NOT NULL,
                    actor_device_id INTEGER DEFAULT NULL,
                    actor_name TEXT NOT NULL DEFAULT '',
                    actor_ip TEXT NOT NULL DEFAULT '',
                    action TEXT NOT NULL,
                    target TEXT DEFAULT '',
                    details TEXT DEFAULT '',
                    status TEXT NOT NULL DEFAULT 'ok'
                )
                """
            )
            conn.execute("CREATE INDEX IF NOT EXISTS idx_audit_created ON audit_logs(created_at DESC)")
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS storage_history (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    recorded_at TEXT NOT NULL,
                    total_bytes INTEGER DEFAULT 0,
                    used_bytes INTEGER DEFAULT 0,
                    free_bytes INTEGER DEFAULT 0,
                    photos_bytes INTEGER DEFAULT 0,
                    videos_bytes INTEGER DEFAULT 0,
                    music_bytes INTEGER DEFAULT 0,
                    books_bytes INTEGER DEFAULT 0,
                    other_bytes INTEGER DEFAULT 0,
                    volumes_json TEXT DEFAULT '[]'
                )
                """
            )
            conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_storage_history_recorded ON storage_history(recorded_at)"
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS backup_runs (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    backup_type TEXT NOT NULL,
                    device_id INTEGER DEFAULT NULL,
                    profile_id INTEGER NOT NULL DEFAULT 1,
                    started_at TEXT NOT NULL,
                    completed_at TEXT DEFAULT NULL,
                    files_scanned INTEGER NOT NULL DEFAULT 0,
                    files_uploaded INTEGER NOT NULL DEFAULT 0,
                    files_skipped INTEGER NOT NULL DEFAULT 0,
                    files_failed INTEGER NOT NULL DEFAULT 0,
                    verified_bytes INTEGER NOT NULL DEFAULT 0,
                    status TEXT NOT NULL,
                    error_message TEXT DEFAULT NULL
                )
                """
            )
            conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_backup_runs_type_comp ON backup_runs(backup_type, completed_at)"
            )
            conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_backup_runs_prof_type_comp ON backup_runs(profile_id, backup_type, completed_at)"
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS upload_sessions (
                    upload_id TEXT PRIMARY KEY,
                    drive TEXT NOT NULL,
                    rel_dir TEXT NOT NULL,
                    filename TEXT NOT NULL,
                    total_bytes INTEGER NOT NULL,
                    received_bytes INTEGER DEFAULT 0,
                    sha256_expected TEXT DEFAULT '',
                    conflict_mode TEXT DEFAULT 'fail',
                    temp_path TEXT NOT NULL,
                    status TEXT DEFAULT 'active',
                    source_mtime_ms INTEGER DEFAULT NULL,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                )
                """
            )
            up_cols = {r["name"] for r in conn.execute("PRAGMA table_info(upload_sessions)").fetchall()}
            if "source_mtime_ms" not in up_cols:
                conn.execute("ALTER TABLE upload_sessions ADD COLUMN source_mtime_ms INTEGER DEFAULT NULL")
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS folders (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    drive TEXT NOT NULL,
                    rel_path TEXT NOT NULL,
                    name TEXT NOT NULL,
                    parent_rel_path TEXT NOT NULL DEFAULT '',
                    modified_at TEXT NOT NULL DEFAULT '',
                    UNIQUE(drive, rel_path)
                )
                """
            )
            conn.execute("CREATE INDEX IF NOT EXISTS idx_folders_drive ON folders(drive)")
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS indexed_documents (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    drive TEXT NOT NULL,
                    rel_path TEXT NOT NULL,
                    filename TEXT NOT NULL,
                    ext TEXT NOT NULL DEFAULT '',
                    size_bytes INTEGER DEFAULT 0,
                    modified_at TEXT NOT NULL DEFAULT '',
                    content_excerpt TEXT NOT NULL DEFAULT '',
                    updated_at TEXT NOT NULL DEFAULT '',
                    UNIQUE(drive, rel_path)
                )
                """
            )
            conn.execute("CREATE INDEX IF NOT EXISTS idx_docs_drive ON indexed_documents(drive)")
            conn.execute(
                """
                CREATE VIRTUAL TABLE IF NOT EXISTS search_fts USING fts5(
                    entity_type,
                    entity_id UNINDEXED,
                    drive UNINDEXED,
                    rel_path,
                    title,
                    subtitle,
                    body_text,
                    size_bytes UNINDEXED,
                    item_date UNINDEXED,
                    tokenize='unicode61 remove_diacritics 2'
                )
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS download_jobs (
                    job_id TEXT PRIMARY KEY,
                    url TEXT NOT NULL,
                    drive TEXT NOT NULL,
                    mode TEXT NOT NULL DEFAULT 'mixed',
                    status TEXT NOT NULL DEFAULT 'running',
                    progress_percent REAL NOT NULL DEFAULT 0.0,
                    current_item TEXT NOT NULL DEFAULT '',
                    downloaded_count INTEGER NOT NULL DEFAULT 0,
                    skipped_count INTEGER NOT NULL DEFAULT 0,
                    failed_count INTEGER NOT NULL DEFAULT 0,
                    failed_items_json TEXT NOT NULL DEFAULT '[]',
                    log_tail_json TEXT NOT NULL DEFAULT '[]',
                    output_folder TEXT NOT NULL DEFAULT '',
                    failure_category TEXT,
                    profile_id INTEGER NOT NULL DEFAULT 1,
                    playlist_name TEXT DEFAULT '',
                    playlist_id INTEGER DEFAULT NULL,
                    already_on_server INTEGER NOT NULL DEFAULT 0,
                    missing_count INTEGER NOT NULL DEFAULT 0,
                    added_to_playlist INTEGER NOT NULL DEFAULT 0,
                    created_at TEXT NOT NULL DEFAULT '',
                    updated_at TEXT NOT NULL DEFAULT ''
                )
                """
            )
            dj_cols = {r["name"] for r in conn.execute("PRAGMA table_info(download_jobs)").fetchall()}
            if "profile_id" not in dj_cols:
                conn.execute("ALTER TABLE download_jobs ADD COLUMN profile_id INTEGER NOT NULL DEFAULT 1")
            if "playlist_name" not in dj_cols:
                conn.execute("ALTER TABLE download_jobs ADD COLUMN playlist_name TEXT DEFAULT ''")
            if "playlist_id" not in dj_cols:
                conn.execute("ALTER TABLE download_jobs ADD COLUMN playlist_id INTEGER DEFAULT NULL")
            if "already_on_server" not in dj_cols:
                conn.execute("ALTER TABLE download_jobs ADD COLUMN already_on_server INTEGER NOT NULL DEFAULT 0")
            if "missing_count" not in dj_cols:
                conn.execute("ALTER TABLE download_jobs ADD COLUMN missing_count INTEGER NOT NULL DEFAULT 0")
            if "added_to_playlist" not in dj_cols:
                conn.execute("ALTER TABLE download_jobs ADD COLUMN added_to_playlist INTEGER NOT NULL DEFAULT 0")
            conn.commit()
        finally:
            conn.close()


_WARNED_UNAVAILABLE_ROOTS: set[str] = set()


def ensure_drive_roots() -> None:
    """Create configured drive directories and Media folder when the parent drive is mounted."""
    for name, raw_path in DRIVES.items():
        warn_key = f"{name}:{raw_path}"
        try:
            root = Path(raw_path)
            if root.anchor and not Path(root.anchor).exists():
                if warn_key not in _WARNED_UNAVAILABLE_ROOTS:
                    _WARNED_UNAVAILABLE_ROOTS.add(warn_key)
                    print(f"[WARN] Drive '{name}' at '{raw_path}' is unavailable/unmounted; skipping initialization.")
                continue
            root.mkdir(parents=True, exist_ok=True)
            (root / "Media").mkdir(parents=True, exist_ok=True)
            _WARNED_UNAVAILABLE_ROOTS.discard(warn_key)
        except OSError as exc:
            if warn_key not in _WARNED_UNAVAILABLE_ROOTS:
                _WARNED_UNAVAILABLE_ROOTS.add(warn_key)
                print(f"[WARN] Could not initialize drive '{name}' at '{raw_path}': {exc}")


init_db()
init_books_db(get_db, _db_lock)
ensure_drive_roots()
