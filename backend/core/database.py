import sqlite3
import threading
from pathlib import Path

from backend.core.config import DB_PATH, DRIVES
from books import init_books_db

_db_lock = threading.Lock()


def get_db() -> sqlite3.Connection:
    conn = sqlite3.connect(DB_PATH, check_same_thread=False)
    conn.row_factory = sqlite3.Row
    return conn


def init_db() -> None:
    with _db_lock:
        conn = get_db()
        try:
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
            conn.execute("CREATE INDEX IF NOT EXISTS idx_media_hash ON media(hash)")
            conn.execute("CREATE INDEX IF NOT EXISTS idx_media_taken ON media(taken_at DESC)")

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
            conn.execute("CREATE INDEX IF NOT EXISTS idx_play_logs_key ON play_logs(track_key)")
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
                    name TEXT NOT NULL,
                    created_at TEXT NOT NULL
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
            conn.execute(
                "DELETE FROM media WHERE LOWER(rel_path) LIKE 'music/%' OR LOWER(rel_path) LIKE '%/music/%'"
            )
            pl_rows = conn.execute("SELECT id, name FROM playlists ORDER BY id ASC").fetchall()
            seen_names: dict[str, int] = {}
            for pr in pl_rows:
                key = (pr["name"] or "").strip().lower()
                if not key:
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
            conn.commit()
        finally:
            conn.close()


def ensure_drive_roots() -> None:
    """Create configured drive directories and Media folder if they do not exist."""
    for name, raw_path in DRIVES.items():
        try:
            root = Path(raw_path)
            root.mkdir(parents=True, exist_ok=True)
            (root / "Media").mkdir(parents=True, exist_ok=True)
        except OSError as exc:
            print(f"[WARN] Could not initialize drive '{name}' at '{raw_path}': {exc}")


init_db()
init_books_db(get_db, _db_lock)
ensure_drive_roots()
