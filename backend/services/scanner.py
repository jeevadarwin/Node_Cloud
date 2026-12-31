import hashlib
import json
import os
import re
import sqlite3
import sys
from datetime import datetime
from pathlib import Path
from typing import Optional

import mutagen

import backend.core.config as cfg_mod
from backend.core.config import (
    AUDIO_EXTS,
    BACKUPS_DIR,
    BASE_DIR,
    CACHE_DIR,
    CACHE_SUBDIR_NAMES,
    CHUNK_SIZE,
    COVER_DIR,
    DATA_DIR,
    DB_PATH,
    DRIVES,
    IMAGE_EXTS,
    SKIP_SCAN_DIRS,
    THUMB_DIR,
    VIDEO_EXTS,
    VIDEO_THUMB_DIR,
    find_ffmpeg,
)
from backend.core.database import _db_lock, get_db
from backend.services.thumbnails import (
    cache_track_cover,
    extract_audio_cover_bytes,
    extract_exif_and_thumb,
    generate_gallery_video_thumb,
    generate_video_thumb,
    probe_video,
    probe_video_streams,
)

_YTDLP_TEMP_RE = re.compile(r"(\.f\d{2,4}\.[^.]+|\.temp\.[^.]+|\.part-frag\d*)$", re.IGNORECASE)
_STAGING_TEMP_RE = re.compile(r"^\.nodecloud_(?:doc|upload)_.*\.tmp$", re.IGNORECASE)
_COVER_ART_STEMS = {"cover", "folder", "album", "front", "back", "artwork", "thumb"}
_SIDECAR_IMAGE_EXTS = {".jpg", ".jpeg", ".png", ".webp"}
_MUSIC_EXTS_ALL = AUDIO_EXTS | {".mp4", ".m4v", ".webm"}


def _active_thumb_dir() -> Path:
    if THUMB_DIR != cfg_mod.THUMB_DIR:
        return THUMB_DIR
    return cfg_mod.get_cache_thumbnails_dir()


def _active_cover_dir() -> Path:
    if COVER_DIR != cfg_mod.COVER_DIR:
        return COVER_DIR
    return cfg_mod.get_cache_covers_dir()


def _active_video_thumb_dir() -> Path:
    if VIDEO_THUMB_DIR != cfg_mod.VIDEO_THUMB_DIR:
        return VIDEO_THUMB_DIR
    return cfg_mod.get_cache_thumbnails_dir()


def _excluded_server_prefixes() -> list[str]:
    candidates = [BASE_DIR, DATA_DIR, CACHE_DIR, cfg_mod.BASE_DIR, cfg_mod.DATA_DIR, cfg_mod.CACHE_DIR, cfg_mod.get_active_cache_dir()]
    out: list[str] = []
    seen: set[str] = set()
    for p in candidates:
        try:
            k = _physical_file_key(p)
            if k and k not in seen:
                seen.add(k)
                out.append(k)
        except OSError:
            pass
    return out


def _is_excluded_server_or_cache_path(abs_path: Path, excluded_prefixes: Optional[list[str]] = None) -> bool:
    try:
        key = _physical_file_key(abs_path)
    except OSError:
        return False
    prefixes = excluded_prefixes if excluded_prefixes is not None else _excluded_server_prefixes()
    for pref in prefixes:
        if key == pref or key.startswith(pref + os.sep):
            return True
    parts_low = [p.lower() for p in abs_path.parts]
    for part in parts_low:
        if part.startswith(".") or part in CACHE_SUBDIR_NAMES:
            return True
    for i in range(len(parts_low) - 1):
        if parts_low[i] == "data" and parts_low[i + 1] == "cache":
            return True
    return False


def _load_indexed_music_dirs() -> set[str]:
    dirs: set[str] = set()
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute("SELECT drive, rel_path FROM tracks").fetchall()
        finally:
            conn.close()
    for r in rows:
        raw_root = DRIVES.get(r["drive"])
        if not raw_root:
            continue
        fp = Path(raw_root) / r["rel_path"]
        try:
            dirs.add(_physical_file_key(fp.parent))
        except OSError:
            pass
    return dirs


def is_music_cover_or_cache_image(
    file_path: Path,
    root: Optional[Path] = None,
    *,
    music_dirs: Optional[set[str]] = None,
    excluded_prefixes: Optional[list[str]] = None,
) -> bool:
    """Return True for server/cache images, music album art, or music sidecar thumbnails."""
    if _is_excluded_server_or_cache_path(file_path, excluded_prefixes=excluded_prefixes):
        return True
    if root is not None:
        try:
            rel_parts = [p.lower() for p in file_path.relative_to(root).parts[:-1]]
            for part in rel_parts:
                if part.startswith(".") or part in CACHE_SUBDIR_NAMES or part in SKIP_SCAN_DIRS:
                    return True
            for i in range(len(rel_parts) - 1):
                if rel_parts[i] == "data" and rel_parts[i + 1] == "cache":
                    return True
        except ValueError:
            pass
    if is_in_music_folder(file_path, root):
        return True

    parent = file_path.parent
    try:
        parent_key = _physical_file_key(parent)
    except OSError:
        parent_key = ""
    has_indexed_music = bool(music_dirs and parent_key in music_dirs)

    ext_low = file_path.suffix.lower()
    stem_low = file_path.stem.lower()
    has_audio_sibling = False
    if parent.exists() and parent.is_dir():
        try:
            for entry in os.scandir(parent):
                if not entry.is_file(follow_symlinks=False):
                    continue
                ep = Path(entry.name)
                eext = ep.suffix.lower()
                if eext in AUDIO_EXTS:
                    has_audio_sibling = True
                if (
                    ext_low in _SIDECAR_IMAGE_EXTS
                    and eext in _MUSIC_EXTS_ALL
                    and ep.stem.lower() == stem_low
                ):
                    return True
        except OSError:
            pass

    if (has_audio_sibling or has_indexed_music) and (
        stem_low in _COVER_ART_STEMS or stem_low.startswith("albumart") or ext_low in _SIDECAR_IMAGE_EXTS
    ):
        # Standard cover filenames or sidecar images in folders containing music tracks
        if stem_low in _COVER_ART_STEMS or stem_low.startswith("albumart") or has_indexed_music:
            return True
    return False


def purge_music_thumbnails_from_media() -> dict[str, int]:
    """Non-destructive DB cleanup removing music thumbnails and cache images from media & search_fts."""
    music_dirs = _load_indexed_music_dirs()
    excluded_prefixes = _excluded_server_prefixes()
    bad_ids: list[int] = []

    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute("SELECT id, drive, rel_path FROM media").fetchall()
            for r in rows:
                drv = r["drive"]
                rel = normalize_rel_path(r["rel_path"])
                rel_parts = [p.lower() for p in rel.split("/")[:-1] if p]
                flagged = False
                for part in rel_parts:
                    if part.startswith(".") or part in CACHE_SUBDIR_NAMES or part in SKIP_SCAN_DIRS:
                        flagged = True
                        break
                if not flagged:
                    for i in range(len(rel_parts) - 1):
                        if rel_parts[i] == "data" and rel_parts[i + 1] == "cache":
                            flagged = True
                            break
                if not flagged and rel_parts and rel_parts[0] == "music":
                    flagged = True

                raw_root = DRIVES.get(drv)
                if not flagged and raw_root:
                    root = Path(raw_root)
                    fp = root / rel
                    if is_music_cover_or_cache_image(
                        fp,
                        root if root.exists() else None,
                        music_dirs=music_dirs,
                        excluded_prefixes=excluded_prefixes,
                    ):
                        flagged = True

                if flagged:
                    bad_ids.append(int(r["id"]))

            if bad_ids:
                ph = ",".join("?" for _ in bad_ids)
                conn.execute(f"DELETE FROM media_user_state WHERE media_id IN ({ph})", tuple(bad_ids))
                conn.execute(f"DELETE FROM photo_album_items WHERE media_id IN ({ph})", tuple(bad_ids))
                conn.execute(f"UPDATE photo_albums SET cover_media_id = NULL WHERE cover_media_id IN ({ph})", tuple(bad_ids))
                conn.execute(f"DELETE FROM media WHERE id IN ({ph})", tuple(bad_ids))
                try:
                    str_ids = tuple(str(i) for i in bad_ids)
                    conn.execute(
                        f"DELETE FROM search_fts WHERE entity_type = 'photo' AND CAST(entity_id AS TEXT) IN ({ph})",
                        str_ids,
                    )
                except sqlite3.OperationalError:
                    pass
                conn.commit()
        finally:
            conn.close()
    return {"removed": len(bad_ids)}


def _is_ignored_temp_name(name: str) -> bool:
    return (
        not name
        or name.startswith(".")
        or bool(_STAGING_TEMP_RE.match(name))
        or name.lower().endswith(".tmp")
        or is_ytdlp_temp_file(name)
    )


def classify_file(path: Path) -> str:
    ext = path.suffix.lower()
    if ext in AUDIO_EXTS:
        return "audio"
    if ext in VIDEO_EXTS:
        return "video"
    if ext in IMAGE_EXTS:
        return "image"
    return "other"


def compute_sha256(file_path: Path) -> str:
    h = hashlib.sha256()
    with open(file_path, "rb") as f:
        while True:
            chunk = f.read(CHUNK_SIZE)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def is_in_music_folder(file_path: Path, root: Optional[Path] = None) -> bool:
    if root is not None:
        try:
            parts = file_path.relative_to(root).parts
            return len(parts) > 1 and parts[0].lower() == "music"
        except ValueError:
            return False
    return any(p.lower() == "music" for p in file_path.parts)


def find_lyric_file(file_path: Path) -> Optional[Path]:
    lrc = file_path.with_suffix(".lrc")
    if lrc.exists():
        return lrc
    srt = file_path.with_suffix(".srt")
    if srt.exists():
        return srt
    for cand in sorted(file_path.parent.glob(f"{file_path.stem}*.srt")):
        return cand
    return None


def is_ytdlp_temp_file(fname: str) -> bool:
    low = fname.lower()
    if low.startswith(".nodecloud_upload_") or low.endswith((".part", ".ytdl", ".tmp")):
        return True
    return bool(_YTDLP_TEMP_RE.search(fname))


def normalize_rel_path(rel_path: str) -> str:
    """Canonicalize relative path using forward slashes without leading ./ or /."""
    s = (rel_path or "").replace("\\", "/")
    s = re.sub(r"/+", "/", s)
    while s.startswith("./"):
        s = s[2:]
    return s.strip("/")


def _physical_file_key(abs_path: Path) -> str:
    """Return a canonical physical path key (case-normalized on Windows)."""
    return os.path.normcase(os.path.realpath(str(abs_path)))


def _find_existing_track_by_path(conn: sqlite3.Connection, drive: str, rel_path: str):
    norm_rel = normalize_rel_path(rel_path)
    row = conn.execute(
        "SELECT id, file_size FROM tracks WHERE drive = ? AND rel_path = ?",
        (drive, norm_rel),
    ).fetchone()
    if row or sys.platform != "win32":
        return row
    return conn.execute(
        "SELECT id, file_size FROM tracks WHERE LOWER(drive) = LOWER(?) AND LOWER(rel_path) = LOWER(?)",
        (drive, norm_rel),
    ).fetchone()


def deduplicate_same_file_track_rows() -> int:
    """Merge duplicate SQLite track rows that point to the exact same physical file on disk.

    Never deletes any file on disk. Reassigns play_logs, playlist_tracks,
    track_favorites, and playback_sessions to the surviving track_id.
    """
    merged = 0
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                "SELECT id, drive, rel_path FROM tracks ORDER BY id ASC"
            ).fetchall()
            if not rows:
                return 0

            # Track IDs referenced by playlists or play logs for survivor preference
            ref_ids: set[int] = set()
            for r in conn.execute("SELECT DISTINCT track_id FROM playlist_tracks").fetchall():
                ref_ids.add(int(r["track_id"]))
            for r in conn.execute("SELECT DISTINCT track_id FROM play_logs WHERE track_id IS NOT NULL").fetchall():
                ref_ids.add(int(r["track_id"]))

            by_phys: dict[str, list[int]] = {}
            for r in rows:
                raw_root = DRIVES.get(r["drive"])
                if not raw_root:
                    continue
                fp = Path(raw_root) / normalize_rel_path(r["rel_path"])
                if not fp.exists():
                    continue
                pkey = _physical_file_key(fp)
                by_phys.setdefault(pkey, []).append(int(r["id"]))

            dup_ids_all: list[int] = []
            for _pkey, tids in by_phys.items():
                if len(tids) <= 1:
                    continue
                # Prefer referenced track_id, breaking ties by oldest (lowest id)
                tids_sorted = sorted(tids, key=lambda tid: (0 if tid in ref_ids else 1, tid))
                keeper_id = tids_sorted[0]
                dups = tids_sorted[1:]
                for dup_id in dups:
                    conn.execute(
                        "UPDATE play_logs SET track_id = ? WHERE track_id = ?",
                        (keeper_id, dup_id),
                    )
                    # Reassign playlist_tracks without creating duplicate (playlist_id, track_id) pairs
                    pl_rows = conn.execute(
                        "SELECT id, playlist_id FROM playlist_tracks WHERE track_id = ?",
                        (dup_id,),
                    ).fetchall()
                    for plr in pl_rows:
                        exists_in_pl = conn.execute(
                            "SELECT 1 FROM playlist_tracks WHERE playlist_id = ? AND track_id = ?",
                            (plr["playlist_id"], keeper_id),
                        ).fetchone()
                        if exists_in_pl:
                            conn.execute("DELETE FROM playlist_tracks WHERE id = ?", (plr["id"],))
                        else:
                            conn.execute(
                                "UPDATE playlist_tracks SET track_id = ? WHERE id = ?",
                                (keeper_id, plr["id"]),
                            )
                    conn.execute(
                        """
                        INSERT OR IGNORE INTO track_favorites (profile_id, track_id, created_at)
                        SELECT profile_id, ?, created_at FROM track_favorites WHERE track_id = ?
                        """,
                        (keeper_id, dup_id),
                    )
                    conn.execute("DELETE FROM track_favorites WHERE track_id = ?", (dup_id,))
                    conn.execute(
                        "UPDATE playback_sessions SET track_id = ? WHERE track_id = ?",
                        (keeper_id, dup_id),
                    )
                    dup_ids_all.append(dup_id)
                    merged += 1

            if dup_ids_all:
                cleanup_track_ids(conn, dup_ids_all)
                conn.commit()
        finally:
            conn.close()
    return merged


def track_dedupe_key(title: str, artist: str, duration: float, rel_path: str) -> tuple[str, str, int]:
    t = (title or "").strip().lower()
    if not t:
        t = re.sub(r"^\d+\s*-\s*", "", Path(rel_path).stem).strip().lower()
    a = (artist or "").strip().lower()
    d = int(round(duration or 0)) // 5
    return (t, a, d)


def track_identity_key(title: str, artist: str, rel_path: str = "") -> str:
    t = (title or "").strip().lower()
    if not t and rel_path:
        t = re.sub(r"^\d+\s*-\s*", "", Path(rel_path).stem).strip().lower()
    a = (artist or "").strip().lower()
    return f"{t}||{a}"


def relink_play_logs_conn(conn: sqlite3.Connection) -> int:
    """Ensure play_logs rows with track_key point to the active track_id in tracks."""
    tracks_rows = conn.execute("SELECT id, title, artist, rel_path FROM tracks ORDER BY id ASC").fetchall()
    key_to_id: dict[str, int] = {}
    for tr in tracks_rows:
        k = track_identity_key(tr["title"], tr["artist"], tr["rel_path"])
        if k not in key_to_id:
            key_to_id[k] = tr["id"]
    relinked = 0
    orphans = conn.execute(
        """
        SELECT DISTINCT p.track_key, p.track_id
        FROM play_logs p
        LEFT JOIN tracks t ON t.id = p.track_id
        WHERE p.track_key != '' AND (t.id IS NULL OR t.id != p.track_id)
        """
    ).fetchall()
    for o in orphans:
        new_id = key_to_id.get(o["track_key"])
        if new_id and new_id != o["track_id"]:
            cur = conn.execute(
                "UPDATE play_logs SET track_id = ? WHERE track_key = ? AND track_id = ?",
                (new_id, o["track_key"], o["track_id"]),
            )
            relinked += cur.rowcount
    missing = conn.execute(
        """
        SELECT DISTINCT p.track_key
        FROM play_logs p
        WHERE p.track_key != '' AND p.track_id NOT IN (SELECT id FROM tracks)
        """
    ).fetchall()
    for m in missing:
        new_id = key_to_id.get(m["track_key"])
        if new_id:
            cur = conn.execute(
                "UPDATE play_logs SET track_id = ? WHERE track_key = ? AND track_id NOT IN (SELECT id FROM tracks)",
                (new_id, m["track_key"]),
            )
            relinked += cur.rowcount
    return relinked


def get_backup_dirs() -> list[Path]:
    dirs: list[Path] = [BACKUPS_DIR]
    for _dname, raw_path in DRIVES.items():
        root = Path(raw_path)
        if root.exists():
            dirs.append(root / ".nodecloud_backup")
    return dirs


def append_play_journal(entry: dict) -> None:
    line = json.dumps(entry, ensure_ascii=False) + "\n"
    for bdir in get_backup_dirs():
        try:
            bdir.mkdir(parents=True, exist_ok=True)
            jpath = bdir / "play_journal.jsonl"
            with open(jpath, "a", encoding="utf-8") as f:
                f.write(line)
                f.flush()
        except Exception:
            pass


def backup_music_stats_and_db() -> dict:
    """Persist top music, listening time, playlists, and SQLite DB snapshot to data/ + connected HDDs."""
    with _db_lock:
        conn = get_db()
        try:
            all_row = conn.execute(
                "SELECT COALESCE(SUM(seconds_listened),0) AS sec, COALESCE(SUM(completed),0) AS plays FROM play_logs"
            ).fetchone()
            daily_rows = conn.execute(
                """
                SELECT SUBSTR(played_at, 1, 10) AS day,
                       COALESCE(SUM(seconds_listened),0) AS sec,
                       COALESCE(SUM(completed),0) AS plays
                FROM play_logs
                GROUP BY SUBSTR(played_at, 1, 10)
                ORDER BY day DESC
                """
            ).fetchall()
            top_tracks_rows = conn.execute(
                """
                SELECT COALESCE(NULLIF(p.track_key, ''), LOWER(TRIM(COALESCE(t.title, ''))) || '||' || LOWER(TRIM(COALESCE(t.artist, '')))) AS track_key,
                       COALESCE(NULLIF(p.title, ''), t.title, 'Unknown') AS title,
                       COALESCE(NULLIF(p.artist, ''), t.artist, 'Unknown Artist') AS artist,
                       COALESCE(t.album, 'Unknown Album') AS album,
                       COALESCE(t.drive, '') AS drive,
                       COALESCE(t.rel_path, '') AS rel_path,
                       COALESCE(SUM(p.completed), 0) AS plays,
                       COALESCE(SUM(p.seconds_listened), 0) AS seconds_listened,
                       MAX(p.played_at) AS last_played_at
                FROM play_logs p
                LEFT JOIN tracks t ON t.id = p.track_id
                GROUP BY track_key
                ORDER BY seconds_listened DESC, plays DESC
                LIMIT 200
                """
            ).fetchall()
            top_artists_rows = conn.execute(
                """
                SELECT COALESCE(NULLIF(p.artist, ''), t.artist, 'Unknown Artist') AS artist,
                       COALESCE(SUM(p.seconds_listened), 0) AS seconds_listened,
                       COALESCE(SUM(p.completed), 0) AS plays
                FROM play_logs p
                LEFT JOIN tracks t ON t.id = p.track_id
                GROUP BY 1
                ORDER BY seconds_listened DESC
                LIMIT 50
                """
            ).fetchall()
            pl_rows = conn.execute("SELECT id, name, created_at FROM playlists ORDER BY id ASC").fetchall()
            playlists_out = []
            for pl in pl_rows:
                tr_list = conn.execute(
                    """
                    SELECT t.drive, t.rel_path, t.title, t.artist
                    FROM playlist_tracks pt JOIN tracks t ON t.id = pt.track_id
                    WHERE pt.playlist_id = ?
                    ORDER BY pt.position ASC, pt.id ASC
                    """,
                    (pl["id"],),
                ).fetchall()
                playlists_out.append({
                    "name": pl["name"],
                    "created_at": pl["created_at"],
                    "tracks": [dict(x) for x in tr_list],
                })
        finally:
            conn.close()

    snapshot = {
        "updated_at": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
        "all_time_seconds": all_row["sec"],
        "all_time_plays": all_row["plays"],
        "daily_totals": [dict(r) for r in daily_rows],
        "top_tracks": [dict(r) for r in top_tracks_rows],
        "top_artists": [dict(r) for r in top_artists_rows],
        "playlists": playlists_out,
    }
    payload_str = json.dumps(snapshot, ensure_ascii=False, indent=2)

    written_dirs: list[str] = []
    for bdir in get_backup_dirs():
        try:
            bdir.mkdir(parents=True, exist_ok=True)
            tmp_json = bdir / "music_stats_backup.json.tmp"
            final_json = bdir / "music_stats_backup.json"
            tmp_json.write_text(payload_str, encoding="utf-8")
            os.replace(str(tmp_json), str(final_json))

            tmp_db = bdir / "media_backup.db.tmp"
            final_db = bdir / "media_backup.db"
            with _db_lock:
                src_conn = sqlite3.connect(DB_PATH, check_same_thread=False)
                dst_conn = sqlite3.connect(tmp_db)
                try:
                    src_conn.backup(dst_conn)
                finally:
                    dst_conn.close()
                    src_conn.close()
            os.replace(str(tmp_db), str(final_db))
            written_dirs.append(str(bdir))
        except Exception as exc:
            print(f"[WARN] Backup failed in {bdir}: {exc}")

    return {"backed_up_to": written_dirs, "all_time_seconds": all_row["sec"], "all_time_plays": all_row["plays"]}


def restore_music_stats_from_backup() -> dict:
    """Restore any play_logs entries from data/HDD play_journal.jsonl that are missing from media.db."""
    entries: list[dict] = []
    for bdir in get_backup_dirs():
        jpath = bdir / "play_journal.jsonl"
        if not jpath.exists():
            continue
        try:
            with open(jpath, "r", encoding="utf-8", errors="replace") as f:
                for line in f:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        entries.append(json.loads(line))
                    except Exception:
                        continue
        except Exception:
            continue

    if not entries:
        with _db_lock:
            conn = get_db()
            try:
                relinked = relink_play_logs_conn(conn)
                conn.commit()
            finally:
                conn.close()
        return {"restored": 0, "relinked": relinked}

    restored = 0
    with _db_lock:
        conn = get_db()
        try:
            existing_sigs = {
                (r["played_at"], r["track_key"] or "", r["seconds_listened"], r["completed"])
                for r in conn.execute("SELECT played_at, track_key, seconds_listened, completed FROM play_logs").fetchall()
            }
            for e in entries:
                ts = str(e.get("ts") or "")
                tkey = str(e.get("track_key") or "")
                sec = int(e.get("sec") or 0)
                comp = 1 if e.get("completed") else 0
                if not ts or (ts, tkey, sec, comp) in existing_sigs:
                    continue
                conn.execute(
                    "INSERT INTO play_logs (track_id, seconds_listened, completed, played_at, track_key, title, artist) VALUES (?, ?, ?, ?, ?, ?, ?)",
                    (int(e.get("track_id") or 0), sec, comp, ts, tkey, str(e.get("title") or ""), str(e.get("artist") or "")),
                )
                existing_sigs.add((ts, tkey, sec, comp))
                restored += 1
            relinked = relink_play_logs_conn(conn)
            conn.commit()
        finally:
            conn.close()
    return {"restored": restored, "relinked": relinked}


def index_media_file(
    drive: str,
    root: Path,
    file_path: Path,
    precomputed_hash: Optional[str] = None,
    owner_profile_id: Optional[int] = None,
) -> Optional[dict]:
    """Index a single image or video file into SQLite and generate thumbnail if image."""
    if is_music_cover_or_cache_image(file_path, root):
        return None
    ftype = classify_file(file_path)
    if ftype not in ("image", "video"):
        return None

    rel_path = normalize_rel_path(file_path.relative_to(root).as_posix())
    target_phys_key = _physical_file_key(file_path)
    try:
        stat = file_path.stat()
    except OSError:
        return None

    file_size = stat.st_size
    file_hash = precomputed_hash or compute_sha256(file_path)

    if ftype == "image":
        taken_at, width, height, lat, lon = extract_exif_and_thumb(file_path, file_hash)
    else:
        taken_at = datetime.fromtimestamp(stat.st_mtime).strftime("%Y-%m-%d %H:%M:%S")
        width, height, lat, lon = 0, 0, None, None
        generate_gallery_video_thumb(file_path, file_hash)

    with _db_lock:
        conn = get_db()
        try:
            eff_owner = int(owner_profile_id or 1)

            if file_hash:
                dup_row = conn.execute(
                    "SELECT id, drive, rel_path FROM media WHERE hash = ? AND (drive != ? OR rel_path != ?)",
                    (file_hash, drive, rel_path),
                ).fetchone()
                if dup_row:
                    dup_root = DRIVES.get(dup_row["drive"])
                    if dup_root and (Path(dup_root) / dup_row["rel_path"]).exists():
                        return None
            now_idx = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
            conn.execute(
                """
                INSERT INTO media (drive, rel_path, filename, media_type, taken_at, width, height, file_size, hash, latitude, longitude, owner_profile_id, indexed_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(drive, rel_path) DO UPDATE SET
                    filename=excluded.filename,
                    media_type=excluded.media_type,
                    taken_at=excluded.taken_at,
                    width=excluded.width,
                    height=excluded.height,
                    file_size=excluded.file_size,
                    hash=excluded.hash,
                    latitude=excluded.latitude,
                    longitude=excluded.longitude,
                    indexed_at=CASE WHEN COALESCE(media.indexed_at, '') = '' THEN excluded.indexed_at ELSE media.indexed_at END
                """,
                (drive, rel_path, file_path.name, ftype, taken_at, width, height, file_size, file_hash, lat, lon, eff_owner, now_idx),
            )
            conn.commit()
            row = conn.execute(
                "SELECT * FROM media WHERE drive = ? AND rel_path = ?",
                (drive, rel_path),
            ).fetchone()
            return dict(row) if row else None
        finally:
            conn.close()


_WARNED_UNAVAILABLE_SCAN_DRIVES: set[str] = set()


def _resolve_available_drive_root(drive: str, raw_path: str) -> Optional[Path]:
    warn_key = f"{drive}:{raw_path}"
    try:
        root = Path(raw_path)
        if not root.exists() or not root.is_dir():
            if warn_key not in _WARNED_UNAVAILABLE_SCAN_DRIVES:
                _WARNED_UNAVAILABLE_SCAN_DRIVES.add(warn_key)
                print(f"[WARN] Skipping unavailable drive '{drive}' ({raw_path})")
            return None
        resolved = root.resolve()
        _WARNED_UNAVAILABLE_SCAN_DRIVES.discard(warn_key)
        return resolved
    except OSError as exc:
        if warn_key not in _WARNED_UNAVAILABLE_SCAN_DRIVES:
            _WARNED_UNAVAILABLE_SCAN_DRIVES.add(warn_key)
            print(f"[WARN] Skipping unreadable drive '{drive}' ({raw_path}): {exc}")
        return None


def scan_all_drives() -> int:
    """Walk all configured drives, index new/changed media, and prune deleted/excluded entries."""
    indexed_count = 0
    excluded_prefixes = _excluded_server_prefixes()
    music_dirs = _load_indexed_music_dirs()
    photo_skip = SKIP_SCAN_DIRS | CACHE_SUBDIR_NAMES

    for drive, raw_path in DRIVES.items():
        root = _resolve_available_drive_root(drive, raw_path)
        if root is None:
            continue

        # Keep videos explicitly added from other folders in the Media catalog.
        # They are indexed on demand by /api/videos/add-existing and should not
        # be pruned just because the periodic scan walks only <drive>/Media.
        seen_paths: set[str] = set()
        with _db_lock:
            conn = get_db()
            try:
                indexed_rows = conn.execute(
                    "SELECT rel_path FROM videos WHERE drive = ?", (drive,)
                ).fetchall()
            finally:
                conn.close()
        for row in indexed_rows:
            rel = str(row["rel_path"] or "")
            if not rel or rel.split("/", 1)[0].lower() == "media":
                continue
            candidate = (root / rel).resolve()
            if candidate.is_relative_to(root) and candidate.is_file() and classify_file(candidate) == "video":
                seen_paths.add(rel)
        for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
            kept_dirs = []
            cur_dir = Path(dirpath)
            for d in dirnames:
                dl = d.lower()
                if d.startswith(".") or dl in photo_skip:
                    continue
                cand_dir = cur_dir / d
                if _is_excluded_server_or_cache_path(cand_dir, excluded_prefixes=excluded_prefixes):
                    continue
                kept_dirs.append(d)
            dirnames[:] = kept_dirs

            for fname in filenames:
                if _is_ignored_temp_name(fname):
                    continue
                fpath = Path(dirpath) / fname
                ftype = classify_file(fpath)
                if ftype not in ("image", "video"):
                    continue
                if is_music_cover_or_cache_image(
                    fpath,
                    root,
                    music_dirs=music_dirs,
                    excluded_prefixes=excluded_prefixes,
                ):
                    continue
                rel = fpath.relative_to(root).as_posix()
                seen_paths.add(rel)

                with _db_lock:
                    conn = get_db()
                    try:
                        existing = conn.execute(
                            "SELECT id, file_size, hash FROM media WHERE drive = ? AND rel_path = ?",
                            (drive, rel),
                        ).fetchone()
                    finally:
                        conn.close()

                try:
                    fsize = fpath.stat().st_size
                except OSError:
                    continue

                if existing and existing["file_size"] == fsize:
                    if ftype == "image" and not (_active_thumb_dir() / f"{existing['hash']}.webp").exists():
                        extract_exif_and_thumb(fpath, existing["hash"])
                    continue

                if index_media_file(drive, root, fpath):
                    indexed_count += 1

        with _db_lock:
            conn = get_db()
            try:
                rows = conn.execute("SELECT id, rel_path, hash FROM media WHERE drive = ?", (drive,)).fetchall()
                for r in rows:
                    if r["rel_path"] not in seen_paths:
                        conn.execute("DELETE FROM media WHERE id = ?", (r["id"],))
                conn.commit()
            finally:
                conn.close()

    purge_music_thumbnails_from_media()

    try:
        from backend.services.search_index import rebuild_search_index
        rebuild_search_index(scan_files=True)
    except Exception:
        pass

    return indexed_count


def compute_fast_audio_hash(file_path: Path) -> str:
    """Compute fast content fingerprint: SHA-256 of size + first 64 KB + last 64 KB."""
    h = hashlib.sha256()
    try:
        sz = file_path.stat().st_size
        h.update(f"{sz}:".encode("utf-8"))
        with open(file_path, "rb") as f:
            h.update(f.read(65536))
            if sz > 65536:
                f.seek(max(0, sz - 65536))
                h.update(f.read(65536))
    except OSError:
        return ""
    return h.hexdigest()


def _extract_replay_gain_db(easy, full) -> Optional[float]:
    def _parse_db(val: object) -> Optional[float]:
        s = str(val).strip().lower().replace("db", "").strip()
        try:
            v = float(s)
            if -30.0 <= v <= 30.0:
                return round(v, 2)
        except ValueError:
            pass
        return None

    try:
        if easy and easy.tags:
            for key in ("replaygain_track_gain", "REPLAYGAIN_TRACK_GAIN"):
                if key in easy.tags and easy.tags[key]:
                    parsed = _parse_db(easy.tags[key][0])
                    if parsed is not None:
                        return parsed
        if full and full.tags:
            for k, v in full.tags.items():
                ks = str(k).upper()
                if "REPLAYGAIN_TRACK_GAIN" in ks:
                    raw = v[0] if isinstance(v, (list, tuple)) and v else getattr(v, "text", [v])[0] if hasattr(v, "text") else v
                    parsed = _parse_db(raw)
                    if parsed is not None:
                        return parsed
                elif "R128_TRACK_GAIN" in ks:
                    raw = v[0] if isinstance(v, (list, tuple)) and v else v
                    try:
                        q78 = int(str(raw).strip())
                        return round(q78 / 256.0, 2)
                    except ValueError:
                        parsed = _parse_db(raw)
                        if parsed is not None:
                            return parsed
    except Exception:
        pass
    return None


def index_audio_file(
    drive: str,
    root: Path,
    file_path: Path,
    source_video_id: Optional[str] = None,
) -> Optional[int]:
    """Index a single audio file (or .mp4 inside a Music folder) with mutagen metadata, cover art, and .lrc/.srt detection."""
    import uuid

    is_music_mp4 = is_in_music_folder(file_path, root) and file_path.suffix.lower() in {".mp4", ".m4v", ".webm"}
    if classify_file(file_path) != "audio" and not is_music_mp4:
        return None
    rel_path = normalize_rel_path(file_path.relative_to(root).as_posix())
    target_phys_key = _physical_file_key(file_path)
    try:
        stat = file_path.stat()
    except OSError:
        return None
    if stat.st_size < 1024:
        return None

    title = file_path.stem
    artist = "Unknown Artist"
    album = "Unknown Album"
    genre = ""
    album_artist = ""
    year = None
    track_number = None
    replay_gain_db = None
    duration = 0.0
    cover_bytes = None

    try:
        easy = mutagen.File(file_path, easy=True)
        if easy and easy.tags:
            if easy.tags.get("title"):
                title = str(easy.tags["title"][0]).strip() or title
            if easy.tags.get("artist"):
                artist = str(easy.tags["artist"][0]).strip() or artist
            if easy.tags.get("album"):
                album = str(easy.tags["album"][0]).strip() or album
            if easy.tags.get("genre"):
                genre = str(easy.tags["genre"][0]).strip()
            if easy.tags.get("albumartist"):
                album_artist = str(easy.tags["albumartist"][0]).strip()
            if easy.tags.get("date"):
                raw_yr = str(easy.tags["date"][0]).strip()[:4]
                if raw_yr.isdigit():
                    year = int(raw_yr)
            if easy.tags.get("tracknumber"):
                raw_tn = str(easy.tags["tracknumber"][0]).split("/")[0].strip()
                if raw_tn.isdigit():
                    track_number = int(raw_tn)
        full = mutagen.File(file_path)
        if full:
            if getattr(full, "info", None) and getattr(full.info, "length", None):
                duration = float(full.info.length)
            cover_bytes = extract_audio_cover_bytes(full)
        replay_gain_db = _extract_replay_gain_db(easy, full)
    except Exception as exc:
        print(f"[WARN] Mutagen parse failed for {file_path.name}: {exc}")

    lrc_candidate = find_lyric_file(file_path)
    lrc_rel = lrc_candidate.relative_to(root).as_posix() if lrc_candidate else ""
    if artist == "Unknown Artist" and file_path.parent != root:
        artist = file_path.parent.name
    added_at = datetime.fromtimestamp(stat.st_mtime).strftime("%Y-%m-%d %H:%M:%S")
    file_hash = compute_fast_audio_hash(file_path)

    with _db_lock:
        conn = get_db()
        try:
            existing_here = _find_existing_track_by_path(conn, drive, rel_path)
            relocated_id = existing_here["id"] if existing_here else None

            # Check if another configured drive/path already points to the exact same physical file on disk
            if relocated_id is None:
                all_rows = conn.execute(
                    "SELECT id, drive, rel_path FROM tracks WHERE file_size = ? ORDER BY id ASC",
                    (stat.st_size,),
                ).fetchall()
                for c in all_rows:
                    c_root = DRIVES.get(c["drive"])
                    if not c_root:
                        continue
                    c_fp = Path(c_root) / normalize_rel_path(c["rel_path"])
                    if c_fp.exists() and _physical_file_key(c_fp) == target_phys_key:
                        relocated_id = c["id"]
                        break

            if relocated_id is None and file_hash:
                candidates = conn.execute(
                    "SELECT id, drive, rel_path FROM tracks WHERE file_hash = ?",
                    (file_hash,),
                ).fetchall()
                for c in candidates:
                    c_root = DRIVES.get(c["drive"])
                    if not c_root or not (Path(c_root) / normalize_rel_path(c["rel_path"])).exists():
                        relocated_id = c["id"]
                        break

            if relocated_id is not None:
                # If updating rel_path/drive on Windows casing change or relocation, ensure no target collision
                src_vid = (source_video_id or "").strip()
                if existing_here and existing_here["id"] == relocated_id:
                    conn.execute(
                        """
                        UPDATE tracks
                        SET drive=?, rel_path=?, filename=?, title=?, artist=?, album=?,
                            duration=?, file_size=?, lrc_path=?, file_hash=?,
                            genre=?, album_artist=?, year=?, track_number=?, replay_gain_db=?,
                            source_video_id=COALESCE(NULLIF(?, ''), source_video_id)
                        WHERE id=?
                        """,
                        (
                            drive, rel_path, file_path.name, title, artist, album,
                            duration, stat.st_size, lrc_rel, file_hash,
                            genre, album_artist, year, track_number, replay_gain_db, src_vid, relocated_id,
                        ),
                    )
                else:
                    # Keep existing drive/rel_path if it's an overlapping drive pointing to same physical file
                    row_cur = conn.execute("SELECT drive, rel_path FROM tracks WHERE id=?", (relocated_id,)).fetchone()
                    c_root = DRIVES.get(row_cur["drive"]) if row_cur else None
                    same_phys = bool(c_root and (Path(c_root) / normalize_rel_path(row_cur["rel_path"])).exists() and _physical_file_key(Path(c_root) / normalize_rel_path(row_cur["rel_path"])) == target_phys_key)
                    upd_drive = row_cur["drive"] if same_phys else drive
                    upd_rel = normalize_rel_path(row_cur["rel_path"]) if same_phys else rel_path
                    conn.execute(
                        """
                        UPDATE tracks
                        SET drive=?, rel_path=?, filename=?, title=?, artist=?, album=?,
                            duration=?, file_size=?, lrc_path=?, file_hash=?,
                            genre=?, album_artist=?, year=?, track_number=?, replay_gain_db=?,
                            source_video_id=COALESCE(NULLIF(?, ''), source_video_id)
                        WHERE id=?
                        """,
                        (
                            upd_drive, upd_rel, file_path.name, title, artist, album,
                            duration, stat.st_size, lrc_rel, file_hash,
                            genre, album_artist, year, track_number, replay_gain_db, src_vid, relocated_id,
                        ),
                    )
                track_id = relocated_id
            else:
                new_uid = str(uuid.uuid4())
                src_vid = (source_video_id or "").strip()
                conn.execute(
                    """
                    INSERT INTO tracks (drive, rel_path, filename, title, artist, album, duration, file_size, has_cover, lrc_path, added_at, track_uid, file_hash, genre, album_artist, year, track_number, replay_gain_db, source_video_id)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(drive, rel_path) DO UPDATE SET
                        filename=excluded.filename,
                        title=excluded.title,
                        artist=excluded.artist,
                        album=excluded.album,
                        duration=excluded.duration,
                        file_size=excluded.file_size,
                        lrc_path=excluded.lrc_path,
                        file_hash=excluded.file_hash,
                        genre=excluded.genre,
                        album_artist=excluded.album_artist,
                        year=excluded.year,
                        track_number=excluded.track_number,
                        replay_gain_db=excluded.replay_gain_db,
                        source_video_id=COALESCE(NULLIF(excluded.source_video_id, ''), tracks.source_video_id)
                    """,
                    (
                        drive, rel_path, file_path.name, title, artist, album,
                        duration, stat.st_size, lrc_rel, added_at, new_uid, file_hash,
                        genre, album_artist, year, track_number, replay_gain_db, src_vid,
                    ),
                )
                row = conn.execute("SELECT id FROM tracks WHERE drive = ? AND rel_path = ?", (drive, rel_path)).fetchone()
                track_id = row["id"] if row else None
            conn.commit()
        finally:
            conn.close()

    if track_id is not None:
        if cover_bytes:
            has_cov = cache_track_cover(track_id, cover_bytes)
            if has_cov:
                with _db_lock:
                    conn = get_db()
                    try:
                        conn.execute("UPDATE tracks SET has_cover = 1 WHERE id = ?", (track_id,))
                        conn.commit()
                    finally:
                        conn.close()
        else:
            (_active_cover_dir() / f"{track_id}.webp").unlink(missing_ok=True)
            (COVER_DIR / f"{track_id}.webp").unlink(missing_ok=True)
            with _db_lock:
                conn = get_db()
                try:
                    conn.execute("UPDATE tracks SET has_cover = 0 WHERE id = ?", (track_id,))
                    conn.commit()
                finally:
                    conn.close()
    return track_id


def cleanup_track_ids(conn: sqlite3.Connection, track_ids: list[int]) -> None:
    """Remove stale tracks & playlist links while NEVER deleting play_logs history."""
    if not track_ids:
        return
    cdir = _active_cover_dir()
    for tid in track_ids:
        tr = conn.execute("SELECT title, artist, rel_path FROM tracks WHERE id = ?", (tid,)).fetchone()
        if tr:
            tkey = track_identity_key(tr["title"], tr["artist"], tr["rel_path"])
            conn.execute(
                "UPDATE play_logs SET track_key = ?, title = ?, artist = ? WHERE track_id = ? AND (track_key = '' OR track_key IS NULL)",
                (tkey, tr["title"], tr["artist"], tid),
            )
        conn.execute("DELETE FROM tracks WHERE id = ?", (tid,))
        conn.execute("DELETE FROM playlist_tracks WHERE track_id = ?", (tid,))
        (cdir / f"{tid}.webp").unlink(missing_ok=True)
        (COVER_DIR / f"{tid}.webp").unlink(missing_ok=True)


def dedupe_music_library(delete_files: bool = False) -> dict:
    """Prune missing/temp track rows and merge DB metadata without deleting real audio files."""
    removed_ids: list[int] = []
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute("SELECT * FROM tracks ORDER BY id ASC").fetchall()
            for r in rows:
                raw_root = DRIVES.get(r["drive"])
                fp = (Path(raw_root) / r["rel_path"]) if raw_root else None
                exists = bool(fp and fp.exists())
                if not exists or r["file_size"] < 1024 or (fp and is_ytdlp_temp_file(fp.name)):
                    removed_ids.append(r["id"])
            cleanup_track_ids(conn, removed_ids)
            conn.commit()
        finally:
            conn.close()
    return {"removed_tracks": len(removed_ids), "deleted_files": 0}


def dedupe_media_library(delete_files: bool = False) -> dict:
    """Prune missing/stale media rows without deleting files automatically."""
    removed_ids: list[int] = []
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                "SELECT id, drive, rel_path, hash FROM media WHERE hash IS NOT NULL AND hash != '' ORDER BY id ASC"
            ).fetchall()
            for r in rows:
                raw_root = DRIVES.get(r["drive"])
                fp = (Path(raw_root) / r["rel_path"]) if raw_root else None
                if not fp or not fp.exists():
                    removed_ids.append(r["id"])
            for mid in removed_ids:
                conn.execute("DELETE FROM media WHERE id = ?", (mid,))
            conn.commit()
        finally:
            conn.close()
    return {"removed_media": len(removed_ids), "deleted_files": 0}


def scan_all_music() -> int:
    """Scan all configured drives for audio files and update tracks table."""
    count = 0
    music_skip = SKIP_SCAN_DIRS | {"ringtones", "notifications", "alarms", ".nodecloud_trash", ".nodecloud_uploads"}
    for drive, raw_path in DRIVES.items():
        root = _resolve_available_drive_root(drive, raw_path)
        if root is None:
            continue
        seen_paths: set[str] = set()

        for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
            dirnames[:] = [d for d in dirnames if not d.startswith(".") and d.lower() not in music_skip]
            for fname in filenames:
                if _is_ignored_temp_name(fname):
                    continue
                fpath = Path(dirpath) / fname
                if not is_in_music_folder(fpath, root):
                    continue
                is_music_mp4 = fpath.suffix.lower() in {".mp4", ".m4v", ".webm"}
                if classify_file(fpath) != "audio" and not is_music_mp4:
                    continue
                rel = normalize_rel_path(fpath.relative_to(root).as_posix())
                seen_paths.add(rel.lower() if sys.platform == "win32" else rel)

                with _db_lock:
                    conn = get_db()
                    try:
                        existing = _find_existing_track_by_path(conn, drive, rel)
                    finally:
                        conn.close()

                try:
                    fsize = fpath.stat().st_size
                except OSError:
                    continue

                if existing and existing["file_size"] == fsize:
                    continue
                if index_audio_file(drive, root, fpath):
                    count += 1

        with _db_lock:
            conn = get_db()
            try:
                rows = conn.execute("SELECT id, rel_path FROM tracks WHERE drive = ?", (drive,)).fetchall()
                to_del = []
                for r in rows:
                    nrp = normalize_rel_path(r["rel_path"])
                    key_p = nrp.lower() if sys.platform == "win32" else nrp
                    if key_p not in seen_paths and not (root / nrp).exists():
                        to_del.append(r["id"])
                cleanup_track_ids(conn, to_del)
                conn.commit()
            finally:
                conn.close()

    deduplicate_same_file_track_rows()

    with _db_lock:
        conn = get_db()
        try:
            active_drives = tuple(DRIVES.keys())
            if active_drives:
                placeholders = ",".join("?" for _ in active_drives)
                stale = conn.execute(f"SELECT id FROM tracks WHERE drive NOT IN ({placeholders})", active_drives).fetchall()
                cleanup_track_ids(conn, [r["id"] for r in stale])
                relink_play_logs_conn(conn)
                conn.commit()
        finally:
            conn.close()
    return count


_SERIES_SXXEXX_RE = re.compile(r"^(?P<show>.+?)[.\s_-]+[Ss](?P<season>\d{1,2})[.\s_-]*[Ee](?P<ep>\d{1,3})(?:[.\s_-]+(?P<title>.+))?$")
_SERIES_NXNN_RE = re.compile(r"^(?P<show>.+?)[.\s_-]+(?P<season>\d{1,2})x(?P<ep>\d{1,3})(?:[.\s_-]+(?P<title>.+))?$")
_SEASON_DIR_RE = re.compile(r"^(?:Season|S)\s*(\d{1,2})$", re.IGNORECASE)
_EP_ONLY_RE = re.compile(r"(?:Episode|Ep|E)\s*(\d{1,3})", re.IGNORECASE)


def _clean_media_title(raw: str) -> str:
    cleaned = re.sub(r"[._]+", " ", raw or "").strip(" -")
    cleaned = re.sub(r"\b(?:1080p|720p|480p|2160p|4K|WEB-DL|WEBRip|BluRay|x264|x265|HEVC|H\.264|AAC)\b.*$", "", cleaned, flags=re.IGNORECASE).strip(" -")
    return cleaned


def parse_series_episode(rel_path: str) -> tuple[str, Optional[int], Optional[int], str]:
    """Parse (series_name, season_number, episode_number, episode_title) from rel_path."""
    p = Path(rel_path)
    stem = p.stem
    for rx in (_SERIES_SXXEXX_RE, _SERIES_NXNN_RE):
        m = rx.match(stem)
        if m:
            show = _clean_media_title(m.group("show"))
            if not show and len(p.parts) >= 2:
                parent_name = p.parent.name
                sm = _SEASON_DIR_RE.match(parent_name)
                show = _clean_media_title(p.parent.parent.name if sm and len(p.parts) >= 3 else parent_name)
            season_num = int(m.group("season"))
            ep_num = int(m.group("ep"))
            ep_title = _clean_media_title(m.group("title") or "")
            return show, season_num, ep_num, ep_title

    # Fallback: <Series>/Season <N>/Episode <M>...
    parts = list(p.parts)
    if len(parts) >= 3:
        for i in range(len(parts) - 2, -1, -1):
            sm = _SEASON_DIR_RE.match(parts[i])
            if sm and i > 0:
                show = _clean_media_title(parts[i - 1])
                if show.lower() in {"media", "videos", "movies"}:
                    continue
                season_num = int(sm.group(1))
                em = _EP_ONLY_RE.search(stem)
                ep_num = int(em.group(1)) if em else None
                return show, season_num, ep_num, _clean_media_title(stem)
    return "", None, None, ""


def index_single_video(drive: str, root: Path, fpath: Path) -> Optional[int]:
    """Index or update a single video file in the videos table and generate its thumbnail."""
    if classify_file(fpath) != "video" or is_ytdlp_temp_file(fpath.name):
        return None
    try:
        stat = fpath.stat()
    except OSError:
        return None

    rel = fpath.relative_to(root).as_posix()
    with _db_lock:
        conn = get_db()
        try:
            existing = conn.execute(
                "SELECT id, size_bytes, thumbnail_path FROM videos WHERE drive = ? AND rel_path = ?",
                (drive, rel),
            ).fetchone()
        finally:
            conn.close()

    if existing and existing["size_bytes"] == stat.st_size:
        if not existing["thumbnail_path"] and find_ffmpeg():
            thumb = generate_video_thumb(existing["id"], fpath, 0.0)
            if thumb:
                with _db_lock:
                    conn = get_db()
                    try:
                        conn.execute("UPDATE videos SET thumbnail_path = ? WHERE id = ?", (thumb, existing["id"]))
                        conn.commit()
                    finally:
                        conn.close()
        return existing["id"]

    parts = rel.split("/")
    folder_cat = parts[0] if len(parts) > 1 else "Root"
    vinfo = probe_video_streams(fpath)
    dur = float(vinfo["duration"] or 0.0)
    res = vinfo["resolution"] or ""
    vcodec = vinfo["video_codec"] or ""
    acodec = vinfo["audio_codec"] or ""
    codec = "/".join(p for p in (vcodec, acodec) if p)
    container = vinfo["container"] or fpath.suffix.lstrip(".").lower()
    subs_json = json.dumps(vinfo["subtitles"])
    series_name, season_num, episode_num, episode_title = parse_series_episode(rel)
    added_at = datetime.fromtimestamp(stat.st_mtime).strftime("%Y-%m-%d %H:%M:%S")

    with _db_lock:
        conn = get_db()
        try:
            conn.execute(
                """
                INSERT INTO videos (
                    drive, rel_path, title, file_path, folder_category, size_bytes,
                    duration, resolution, codec, audio_codec, container, subtitle_tracks_json,
                    series_name, season_number, episode_number, episode_title, added_at
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(drive, rel_path) DO UPDATE SET
                    title=excluded.title,
                    file_path=excluded.file_path,
                    folder_category=excluded.folder_category,
                    size_bytes=excluded.size_bytes,
                    duration=CASE WHEN excluded.duration > 0 THEN excluded.duration ELSE videos.duration END,
                    resolution=CASE WHEN excluded.resolution != '' THEN excluded.resolution ELSE videos.resolution END,
                    codec=CASE WHEN excluded.codec != '' THEN excluded.codec ELSE videos.codec END,
                    audio_codec=CASE WHEN excluded.audio_codec != '' THEN excluded.audio_codec ELSE videos.audio_codec END,
                    container=CASE WHEN excluded.container != '' THEN excluded.container ELSE videos.container END,
                    subtitle_tracks_json=CASE WHEN excluded.subtitle_tracks_json != '[]' THEN excluded.subtitle_tracks_json ELSE videos.subtitle_tracks_json END,
                    series_name=CASE WHEN excluded.series_name != '' THEN excluded.series_name ELSE videos.series_name END,
                    season_number=COALESCE(excluded.season_number, videos.season_number),
                    episode_number=COALESCE(excluded.episode_number, videos.episode_number),
                    episode_title=CASE WHEN excluded.episode_title != '' THEN excluded.episode_title ELSE videos.episode_title END
                """,
                (
                    drive, rel, fpath.stem, str(fpath), folder_cat, stat.st_size,
                    dur, res, codec, acodec, container, subs_json,
                    series_name, season_num, episode_num, episode_title, added_at,
                ),
            )
            conn.commit()
            row = conn.execute("SELECT id FROM videos WHERE drive = ? AND rel_path = ?", (drive, rel)).fetchone()
            vid_id = row["id"] if row else None
        finally:
            conn.close()

    if vid_id is not None:
        thumb = generate_video_thumb(vid_id, fpath, dur)
        if thumb:
            with _db_lock:
                conn = get_db()
                try:
                    conn.execute("UPDATE videos SET thumbnail_path = ? WHERE id = ?", (thumb, vid_id))
                    conn.commit()
                finally:
                    conn.close()
    return vid_id


def scan_all_videos() -> int:
    """Scan only the top-level Media folder on all configured drives for video files."""
    count = 0
    for drive, raw_path in DRIVES.items():
        root = _resolve_available_drive_root(drive, raw_path)
        if root is None:
            continue
        media_root = root / "Media"
        try:
            media_root.mkdir(parents=True, exist_ok=True)
        except OSError as exc:
            print(f"[WARN] Could not prepare Media directory on '{drive}': {exc}")
            continue
        seen_paths: set[str] = set()

        for dirpath, dirnames, filenames in os.walk(media_root, followlinks=False):
            dirnames[:] = [d for d in dirnames if not d.startswith(".") and d.lower() != ".nodecloud_trash"]
            for fname in filenames:
                if _is_ignored_temp_name(fname):
                    continue
                fpath = Path(dirpath) / fname
                if classify_file(fpath) != "video":
                    continue
                rel = fpath.relative_to(root).as_posix()
                seen_paths.add(rel)
                vid_id = index_single_video(drive, root, fpath)
                if vid_id is not None:
                    count += 1

        vdir = _active_video_thumb_dir()
        with _db_lock:
            conn = get_db()
            try:
                rows = conn.execute("SELECT id, rel_path FROM videos WHERE drive = ?", (drive,)).fetchall()
                for r in rows:
                    if r["rel_path"] not in seen_paths:
                        conn.execute("DELETE FROM videos WHERE id = ?", (r["id"],))
                        (vdir / f"{r['id']}.jpg").unlink(missing_ok=True)
                        (VIDEO_THUMB_DIR / f"{r['id']}.jpg").unlink(missing_ok=True)
                conn.commit()
            finally:
                conn.close()

    with _db_lock:
        conn = get_db()
        try:
            active_drives = tuple(DRIVES.keys())
            if active_drives:
                placeholders = ",".join("?" for _ in active_drives)
                stale = conn.execute(f"SELECT id FROM videos WHERE drive NOT IN ({placeholders})", active_drives).fetchall()
                for r in stale:
                    conn.execute("DELETE FROM videos WHERE id = ?", (r["id"],))
                    (_active_video_thumb_dir() / f"{r['id']}.jpg").unlink(missing_ok=True)
                    (VIDEO_THUMB_DIR / f"{r['id']}.jpg").unlink(missing_ok=True)
                conn.commit()
        finally:
            conn.close()
    return count


def prune_missing_media_db() -> dict:
    removed_tracks = 0
    removed_videos = 0
    removed_media = 0
    vdir = _active_video_thumb_dir()
    with _db_lock:
        conn = get_db()
        try:
            for table in ("tracks", "videos", "media"):
                rows = conn.execute(f"SELECT id, drive, rel_path FROM {table}").fetchall()
                bad_ids = []
                for r in rows:
                    raw_root = DRIVES.get(r["drive"])
                    if not raw_root:
                        bad_ids.append(r["id"])
                        continue
                    fp = Path(raw_root) / r["rel_path"]
                    if not fp.exists() or is_ytdlp_temp_file(fp.name):
                        bad_ids.append(r["id"])
                if bad_ids:
                    if table == "tracks":
                        cleanup_track_ids(conn, bad_ids)
                        removed_tracks = len(bad_ids)
                    elif table == "videos":
                        for vid in bad_ids:
                            conn.execute("DELETE FROM videos WHERE id = ?", (vid,))
                            (vdir / f"{vid}.jpg").unlink(missing_ok=True)
                            (VIDEO_THUMB_DIR / f"{vid}.jpg").unlink(missing_ok=True)
                        removed_videos = len(bad_ids)
                    else:
                        for mid in bad_ids:
                            conn.execute("DELETE FROM media WHERE id = ?", (mid,))
                        removed_media = len(bad_ids)
            conn.commit()
        finally:
            conn.close()
    return {"tracks": removed_tracks, "videos": removed_videos, "media": removed_media}
